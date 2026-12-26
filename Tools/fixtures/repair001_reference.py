#!/usr/bin/env python3
"""Independent reference of techcard REPAIR-001 (repair of workbooks that Excel does not open). Dev tool, stdlib only.

Written from the card, not from the design of the core or from Swift code, so that it can disagree with both. It reads
the parts of a workbook and answers: what is edited (cause, place, loss, before, after), what is left because the card
does not repair it, which parts change and how, what the person is warned about. Nothing is written.

  python3 -I Tools/fixtures/repair001_reference.py plan <book>...     # JSON lines; prints content: public books only
  python3 -I Tools/fixtures/repair001_reference.py count <book>...    # causes and numbers only, no names of anything

Causes carry the numbers of the cards A-09 and REPAIR-001; "args" is a function without a required argument (2.4.1).
Losses: none, alreadyLost, noticeable, formula, data. A repaired copy exists only when nothing is left (7.1).

A book whose parts have \\ in their names, or a workbook part in UTF-16, is answered "unreadable": the product only
analyses the first, and this script does not decode the second. That answer is no claim about Excel.

Where the card leaves a choice, this file makes one and the fixtures state it:
- a name takes the sheet in quotes only when Excel needs them;
- a new relationship is written last in its file, a missing calcPr where the schema has it;
- the number in mergeCells/@count follows the ranges (keeping the old one is allowed too);
- a text cut right behind a space gets xml:space="preserve"; a space at its start is no reason, it was there before;
- after a cut of formatted text, runs wholly behind the cut go away: empty ones could be cause 24;
- the cells of causes 14 and K1 lose t together with v: it describes a value that is no longer there;
- what is said to be gone is looked for in every part of the file: by its name, its type and its root, whatever leads
  to it; if something may be it, or cannot be read, the cause stays (see "gone");
- a lost string in a heading of a table is one edit, K2: the name of the column takes the cell.
"""
import collections
import json
import posixpath
import re
import struct
import sys
import zipfile
from html import unescape
from urllib.parse import quote, unquote

MAIN = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
R = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
XDR = "http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing"
A = "http://schemas.openxmlformats.org/drawingml/2006/main"
MC = "http://schemas.openxmlformats.org/markup-compatibility/2006"
WORKSHEET_TYPE = "application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"
PROPERTIES = ("core-properties", "extended-properties", "custom-properties", "thumbnail")
TYPES = "[Content_Types].xml"
RELATIONSHIPS = "http://schemas.openxmlformats.org/package/2006/relationships"
# kind of the relationship: root, end of the content type, usual name without its number
SIGNS = {
    "sharedStrings": ("sst", "sharedStrings+xml", "sharedStrings"), "styles": ("styleSheet", ".styles+xml", "styles"),
    "theme": ("theme", ".theme+xml", "theme"), "externalLink": ("externalLink", "externalLink+xml", "externalLink"),
    "worksheet": ("worksheet", ".worksheet+xml", None), "customXml": (None, None, None),
    "core-properties": ("coreProperties", "core-properties+xml", "core"),
    "extended-properties": ("Properties", "extended-properties+xml", "app"),
    "custom-properties": ("Properties", "custom-properties+xml", "custom"), "thumbnail": (None, None, "thumbnail"),
}


# ------------------------------------------------------------------ XML with positions

TOKEN = re.compile(r"""<!--.*?-->|<\?.*?\?>|<!\[CDATA\[.*?\]\]>|<(/?)([^\s/>!?]+)((?:\s+[^\s=/>]+\s*=\s*(?:"[^"]*"|'[^']*'))*)\s*(/?)>""", re.S)
ATTRIBUTE = re.compile(r"""\s+([^\s=/>]+)\s*=\s*(?:"([^"]*)"|'([^']*)')""", re.S)


class Node:
    """start...open_end is the opening tag, close_start...end the closing one (both empty places for <a/>)."""
    __slots__ = ("name", "tag_text", "start", "open_end", "close_start", "end", "kids", "parent", "empty", "source", "_at")

    def __init__(self, name, attributes, start, open_end, parent, empty, source):
        self.name, self.tag_text, self.start, self.open_end, self.parent = name, attributes, start, open_end, parent
        self.empty, self.source, self.kids, self._at = empty, source, [], None
        self.close_start = self.end = open_end

    @property
    def local(self):
        return self.name.rpartition(":")[2]

    @property
    def prefix(self):
        return self.name.rpartition(":")[0]

    @property
    def attributes(self):
        """name: (value, start of the value, its end, start of the attribute with its space, its end)"""
        if self._at is None:
            base = self.start + 1 + len(self.name)
            self._at = {}
            for m in ATTRIBUTE.finditer(self.tag_text):
                group = 2 if m[2] is not None else 3
                self._at[m[1]] = (unescape(m[group]), base + m.start(group), base + m.end(group), base + m.start(), base + m.end())
        return self._at

    def get(self, name, default=None):
        found = self.attributes.get(name)
        return found[0] if found else default

    def namespace(self, prefix):
        node, key = self, "xmlns:" + prefix if prefix else "xmlns"
        while node is not None:
            if "xmlns" in node.tag_text and key in node.attributes:
                return node.attributes[key][0]
            node = node.parent
        return ""

    @property
    def uri(self):
        return self.namespace(self.prefix)

    def related(self):
        """The r:id of the element, whatever its prefix is: (attribute name, value)."""
        for name, found in self.attributes.items():
            if name.endswith(":id") and self.namespace(name.partition(":")[0]).endswith("/relationships"):
                return name, found[0]
        return None, ""

    @property
    def text(self):
        out, at = [], self.open_end
        for kid in self.kids:
            out.append(self.source[at:kid.start])
            at = kid.end
        raw = "".join([*out, self.source[at:self.close_start]])
        if "<" in raw:
            raw = re.sub(r"<!--.*?-->|<\?.*?\?>", "", raw, flags=re.S)
            return "".join(p[9:-3] if p.startswith("<![CDATA[") else unescape(p)
                           for p in re.split(r"(<!\[CDATA\[.*?\]\]>)", raw, flags=re.S))
        return unescape(raw)

    @property
    def raw(self):
        return self.source[self.start:self.end]

    def all(self, *names):
        stack = list(reversed(self.kids))
        while stack:
            node = stack.pop()
            if not names or node.local in names:
                yield node
            stack.extend(reversed(node.kids))

    def kid(self, name):
        return next((k for k in self.kids if k.local == name), None)

    def named(self, name):
        return [k for k in self.kids if k.local == name]


def parse(source):
    if "<!DOCTYPE" in source:
        raise ValueError("DTD")
    top, node = None, None
    for m in TOKEN.finditer(source):
        if m[2] is None:
            continue
        if m[1]:
            if node is None or node.name != m[2]:
                raise ValueError("tags do not match")
            node.close_start, node.end = m.start(), m.end()
            node = node.parent
            continue
        new = Node(m[2], m[3], m.start(), m.end(), node, bool(m[4]), source)
        if node is not None:
            node.kids.append(new)
        elif top is None:
            top = new
        if not m[4]:
            node = new
    if top is None or node is not None:
        raise ValueError("not closed")
    return top


def content(text):
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def attribute(text):
    return content(text).replace('"', "&quot;").replace("\n", "&#10;").replace("\t", "&#9;")


def canonical(data):
    """For a comparison that forgives only the order of attributes, <a/> for <a></a> and ways to escape."""
    top, out = parse(data.decode("utf-8-sig") if isinstance(data, bytes) else data), []

    def walk(node):
        out.append(("<", node.name, tuple(sorted((k, v[0]) for k, v in node.attributes.items()))))
        at = node.open_end
        for kid in node.kids:
            out.append(unescape(node.source[at:kid.start]))
            walk(kid)
            at = kid.end
        out.append(unescape(node.source[at:node.close_start]))
        out.append(">")
    walk(top)
    return [x for x in out if x != ""]


# ------------------------------------------------------------------ text as Excel counts it

ATOM = re.compile(r"_x[0-9A-Fa-f]{4}_|.", re.S)


def size(atom):
    return 2 if len(atom) == 1 and ord(atom) > 0xFFFF else 1


def units(text):
    return sum(map(size, ATOM.findall(text))) if len(text) > 15 else len(text)


def cut(text, limit):
    """The longest start of the text within `limit` UTF-16 units, no pair and no _xHHHH_ split."""
    total, end = 0, 0
    for m in ATOM.finditer(text):
        total += size(m[0])
        if total > limit:
            break
        end = m.end()
    return text[:end]


def decoded(text):
    return re.sub(r"_x([0-9A-Fa-f]{4})_", lambda m: chr(int(m[1], 16)), text or "")


def same_heading(cell, column):
    def plain(text):
        return re.sub(r"\s+", " ", decoded(text)).strip().casefold()
    return plain(cell) == plain(column)


# ------------------------------------------------------------------ formulas

ERROR = r"\#(?:REF!|N/A|NAME\?|DIV/0!|NULL!|NUM!|VALUE!|SPILL!|CALC!|FIELD!|BLOCKED!|CONNECT!|GETTING_DATA)"
LEX = re.compile(rf"""
    (?P<string>"(?:[^"]|"")*") | (?P<error>{ERROR})
  | (?P<sheet>(?:\[[^\[\]]*\])?(?:'(?:[^']|'')*'|[\w.\\?]+(?::[\w.\\?]+)?)!|\[[^\[\]]*\]!)
  | (?P<bracket>\[) | (?P<word>[\w.\\?$]+) | (?P<other>.)""", re.X | re.S)


def lex(formula):
    """(kind, start, end) of a formula; a [...] with everything inside is one "bracket"."""
    out, at = [], 0
    while at < len(formula):
        m = LEX.match(formula, at)
        kind, end = m.lastgroup, m.end()
        if kind == "bracket":
            depth, end = 1, m.end()
            while end < len(formula) and depth:
                c = formula[end]
                end += 1
                if c == "'":
                    end += 1
                depth += (c == "[") - (c == "]")
        out.append((kind, at, end))
        at = end
    return out


def number_of_column(letters):
    n = 0
    for c in letters.upper():
        n = n * 26 + ord(c) - 64
    return n


def letters_of(column):
    out = ""
    while column:
        column, rest = divmod(column - 1, 26)
        out = chr(65 + rest) + out
    return out


def address(text):
    """(column, row) of A1, or None."""
    m = re.fullmatch(r"\$?([A-Za-z]{1,3})\$?0*(\d{1,7})", text or "")
    if not m or not m[2]:
        return None
    place = number_of_column(m[1]), int(m[2])
    return place if place[0] <= 16384 and 1 <= place[1] <= 1048576 else None


def bare_references(formula):
    """Addresses that name no sheet: (start, end). The second corner of Data!A1:B2 belongs to the first."""
    tokens, out = lex(formula), []
    for i, (kind, start, end) in enumerate(tokens):
        if kind != "word" or not address(formula[start:end]) or formula[end:end + 1] in ("(", "["):
            continue
        before = [formula[s:e] if k != "sheet" else "!" for k, s, e in tokens[max(0, i - 3):i]]
        if before[-1:] == ["!"] or (before[-1:] == [":"] and len(before) == 3 and before[0] == "!"):
            continue
        if before[-1:] == [":"] and out and out[-1][1] == start - 1:
            out[-1] = (out[-1][0], end)
        else:
            out.append((start, end))
    return out


def bad_address(formula):
    """A word with $ that is no address: $f5a$5, $#REF!.$A$1."""
    for kind, start, end in lex(formula):
        if kind == "word" and "$" in formula[start:end] and not re.fullmatch(
                r"\$?[A-Za-z]{1,3}\$?\d{1,7}|\$?[A-Za-z]{1,3}|\$?\d{1,7}", formula[start:end]):
            return True
    return False


def calls(formula, names):
    """(start of the name, its end, number of arguments) of every call; an empty list counts as 0."""
    tokens = lex(formula)
    for i, (kind, start, end) in enumerate(tokens[:-1]):
        if kind != "word" or formula[start:end].upper() not in names or formula[end] != "(":
            continue
        depth, count, filled = 0, 1, False
        for k, s, e in tokens[i + 1:]:
            c = formula[s:e]
            depth += c in ("(", "{")
            if c in (")", "}"):
                depth -= 1
                if not depth:
                    break
            elif c == "," and depth == 1:
                count += 1
            elif depth and s > end and not c.isspace():
                filled = True
        yield start, end, count if filled or count > 1 else 0


def lost_link(formula, links):
    for kind, start, end in lex(formula):
        m = re.match(r"'?\[(\d+)\]", formula[start:end]) if kind == "sheet" else None
        if m and int(m[1]) > links:
            return True
    return False


def names_sheet(formula):
    """K10: a reference with the name of a sheet, except Sheet!#REF!."""
    tokens = lex(formula)
    return any(k == "sheet" and tokens[i + 1][0] != "error" for i, (k, _, _) in enumerate(tokens[:-1]))


def sheet_prefix(sheet):
    """Always in quotes: which names may stand without them is a question we do not have to answer."""
    return "'" + sheet.replace("'", "''") + "'!"


def computed_address(formula):
    """INDIRECT(A1): an address that is not one text constant. The functions of worksheets only; NAME-001 has the rest."""
    calls = re.finditer(r"(?<![\w.])(?:_xl\w+\.)*(?:INDIRECT|HYPERLINK|EVALUATE|TEXTREF)\s*\(\s*", formula, re.I)
    return any(not re.match(r'"(?:[^"]|"")*"\s*[,)]', formula[m.end():]) for m in calls)


def renamed(formula, names):
    """The formula with the sheets of `names` (casefolded old: new) called anew; [1]Sheet! is a sheet of another book."""
    out, at = [], 0
    for kind, start, end in lex(formula):
        if kind != "sheet":
            continue
        whole = formula[start:end - 1]
        book = re.match(r"\[[^\]]*\]", whole)
        quoted = whole.startswith("'")
        inner = whole[1:-1].replace("''", "'") if quoted else whole
        if book or inner.startswith("["):
            continue
        ends = [names.get(x.casefold(), x) for x in inner.split(":")]
        if ends == inner.split(":"):
            continue
        new = ":".join(ends)
        out += [formula[at:start], sheet_prefix(new)]
        at = end
    return "".join([*out, formula[at:]])


def renamed_source(text, names):
    """pivotSource/name: [This book.xlsx]Sheet!PivotTable1, the sheet without quotes even when it has spaces."""
    m = re.fullmatch(r"((?:\[[^\]]*\])?)(.*)(![^!]*)", text, re.S)
    return m[1] + names.get(m[2].casefold(), m[2]) + m[3] if m else text


def looks_like_address(name):
    return bool(address(name)) and "$" not in name or bool(re.fullmatch(r"(?i)(?=.)(r\d*)?(c\d*)?", name or ""))


# ------------------------------------------------------------------ VBA, for a warning only (MS-OVBA 2.4.1, MS-CFB)

def macro_text(data):
    """The sources of all modules in one string, or None when they cannot be read."""
    try:
        sector, mini_sector = 1 << struct.unpack_from("<H", data, 30)[0], 64
        fat_sectors = [s for s in struct.unpack_from("<109I", data, 76) if s < 0xFFFFFFFA]
        fat = [x for s in fat_sectors for x in struct.unpack_from(f"<{sector // 4}I", data, (s + 1) * sector)]

        def chain(table, first, width, body, shift):
            out, seen = b"", 0
            while first < 0xFFFFFFFA and seen <= len(table):
                out += body[(first + shift) * width:(first + shift + 1) * width]
                first, seen = table[first], seen + 1
            return out
        folder = chain(fat, struct.unpack_from("<I", data, 48)[0], sector, data, 1)
        small = chain(fat, struct.unpack_from("<I", data, 60)[0], sector, data, 1)
        mini_fat = struct.unpack(f"<{len(small) // 4}I", small)
        streams, mini = {}, b""
        for at in range(0, len(folder), 128):
            length, kind = struct.unpack_from("<HB", folder, at + 64)
            first, big = struct.unpack_from("<IQ", folder, at + 116)
            name = folder[at:at + max(0, length - 2)].decode("utf-16-le")
            if kind == 5:
                mini = chain(fat, first, sector, data, 1)[:big]
            elif kind == 2:
                body = chain(mini_fat, first, mini_sector, mini, 0) if big < 4096 else chain(fat, first, sector, data, 1)
                streams[name] = body[:big]
        directory, texts, at, page, offset, module = unpacked(streams["dir"]), [], 0, 1252, 0, ""
        while at + 6 <= len(directory):
            kind, length = struct.unpack_from("<HI", directory, at)
            length = 6 if kind == 9 else length
            body = directory[at + 6:at + 6 + length]
            at += 6 + length
            if kind == 3:
                page = struct.unpack("<H", body)[0]
            elif kind == 0x1A:
                module = body.decode(f"cp{page}")
            elif kind == 0x31:
                offset = struct.unpack("<I", body)[0]
            elif kind == 0x2B:
                texts.append(unpacked(streams[module][offset:]).decode(f"cp{page}", "replace"))
        return "\n".join(texts)
    except (struct.error, KeyError, IndexError, UnicodeError, LookupError, ValueError):
        return None


def unpacked(data):
    if data[:1] != b"\x01":
        raise ValueError("not compressed")
    out, at = bytearray(), 1
    while at + 2 <= len(data):
        head = struct.unpack_from("<H", data, at)[0]
        stop, at, base = at + (head & 0xFFF) + 3, at + 2, len(out)
        if not head & 0x8000:
            out += data[at:stop]
            at = stop
            continue
        while at < min(stop, len(data)):
            flags = data[at]
            at += 1
            for bit in range(8):
                if at >= min(stop, len(data)):
                    break
                if flags >> bit & 1:
                    token = struct.unpack_from("<H", data, at)[0]
                    bits = max(4, (len(out) - base - 1).bit_length())
                    back, length = (token >> (16 - bits)) + 1, (token & (0xFFFF >> bits)) + 3
                    for _ in range(length):
                        out.append(out[-back])
                    at += 2
                else:
                    out.append(data[at])
                    at += 1
    return bytes(out)


# ------------------------------------------------------------------ the repair

SHEET_ORDER = """sheetPr dimension sheetViews sheetFormatPr cols sheetData sheetCalcPr sheetProtection protectedRanges
scenarios autoFilter sortState dataConsolidate customSheetViews mergeCells phoneticPr conditionalFormatting
dataValidations hyperlinks printOptions pageMargins pageSetup headerFooter rowBreaks colBreaks customProperties
cellWatches ignoredErrors smartTags drawing legacyDrawing legacyDrawingHF drawingHF picture oleObjects controls
webPublishItems tableParts extLst""".split()
WORKBOOK_ORDER = """fileVersion fileSharing workbookPr workbookProtection bookViews sheets functionGroups externalReferences
definedNames calcPr oleSize customWorkbookViews pivotCaches smartTagPr smartTagTypes webPublishing fileRecoveryPr
webPublishObjects extLst""".split()
STYLE_ORDER = "numFmts fonts fills borders cellStyleXfs cellXfs cellStyles dxfs tableStyles colors extLst".split()
DXF_ORDER = "font numFmt fill alignment border protection extLst".split()
SUBTOTALS = {101: "average", 102: "countNums", 103: "count", 104: "max", 105: "min", 107: "stdDev", 109: "sum", 110: "var"}
ERRORS = {"#N/A", "#REF!", "#NAME?", "#DIV/0!", "#NULL!", "#NUM!", "#VALUE!", "#GETTING_DATA", "#SPILL!", "#CALC!",
          "#FIELD!", "#BLOCKED!", "#CONNECT!", "#UNKNOWN!", "#BUSY!", "#EXTERNAL!", "#PYTHON!"}
FOREIGN_ERRORS = {  # German and Russian Excel
    "#NV": "#N/A", "#BEZUG!": "#REF!", "#WERT!": "#VALUE!", "#ZAHL!": "#NUM!",
    "#Н/Д": "#N/A", "#ССЫЛКА!": "#REF!", "#ИМЯ?": "#NAME?", "#ДЕЛ/0!": "#DIV/0!", "#ПУСТО!": "#NULL!",
    "#ЧИСЛО!": "#NUM!", "#ЗНАЧ!": "#VALUE!"}
FORMULA_ELEMENTS = {"f", "formula", "formula1", "formula2", "calculatedColumnFormula", "totalsRowFormula", "definedName",
                    "FmlaLink", "FmlaRange", "FmlaPict"}
FORMULA_ATTRIBUTES = {"location", "textlink", "fmlaLink", "fmlaRange"}
PLAIN_TEXT = {"t", "v", "oddHeader", "oddFooter", "evenHeader", "evenFooter", "firstHeader", "firstFooter", "text",
              "author", "font", "div", "p", "span"}
NUMBER = re.compile(r"\s*[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?\s*")
NOT_NUMBERS = {"nan", "inf", "infinity"}


def number(text, default=0.0):
    try:
        return float(text)
    except (TypeError, ValueError):
        return default


class Repair:
    def __init__(self, parts):
        self.source = dict(parts)
        self.parts = dict(parts)
        self.edits, self.left, self.warnings = [], [], set()
        self.removed = []
        self.recalculate = self.formula_gone = False
        self.trees = {}
        self.leads, self.no_list = None, False
        self.run()

    # parts

    def tree(self, part):
        data = self.parts.get(part)
        if data is None:
            return None
        if part not in self.trees or self.trees[part][0] is not data:
            try:
                node = parse(data.decode("utf-8"))
            except (UnicodeDecodeError, ValueError):
                node = None
            self.trees[part] = (data, node)
        return self.trees[part][1]

    def splice(self, part, pieces):
        """pieces: (start, end, new) in the characters of the part as it is now."""
        if not pieces:
            return
        text, out, at = self.parts[part].decode("utf-8"), [], 0
        for start, end, new in sorted(pieces, key=lambda x: x[:2]):
            assert start >= at, (part, "pieces overlap")
            out += [text[at:start], new]
            at = end
        self.parts[part] = "".join([*out, text[at:]]).encode()

    def edit(self, cause, loss, part, at, before, after):
        self.edits.append(dict(cause=str(cause), loss=loss, part=part, at=at, before=before, after=after))

    def leave(self, cause, part, at, why):
        item = dict(cause=str(cause), part=part, at=at, why=why)
        if item not in self.left:
            self.left.append(item)

    # package

    def rels_of(self, part):
        folder, name = posixpath.split(part)
        return posixpath.join(folder, "_rels", name + ".rels")

    def resolve(self, source, target):
        path = target.split("#")[0].replace("\\", "/")
        return path.lstrip("/") if path.startswith("/") else posixpath.normpath(posixpath.join(posixpath.dirname(source), path))

    def find(self, name):
        """The part a name leads to: as written, then without regard to case or %XX (OPC, Part 2, 6.2.2.3)."""
        if name in self.parts:
            return name
        key = unquote(name).lower()
        return next((p for p in self.parts if unquote(p).lower() == key), None)

    def links(self, part):
        """Id: (kind, the part or None, node, the name as written)."""
        root = self.tree(self.rels_of(part) if part else "_rels/.rels")
        out = {}
        if root and root.uri != RELATIONSHIPS:
            return out
        for node in root.named("Relationship") if root else ():
            if (node.get("TargetMode") or "").lower() == "external":
                continue
            name = self.resolve(part, node.get("Target") or "")
            out[node.get("Id")] = ((node.get("Type") or "").rpartition("/")[2], self.find(name), node, name)
        return out

    def target(self, part, kind):
        return next((t for k, t, _, _ in self.links(part).values() if k == kind and t), None)

    def content_type(self, part):
        root = self.tree(TYPES)
        for node in root.named("Override"):
            if (node.get("PartName") or "").lstrip("/").lower() == part.lower():
                return node.get("ContentType")
        extension = part.rpartition(".")[2].lower()
        return next((n.get("ContentType") for n in root.named("Default") if (n.get("Extension") or "").lower() == extension), None)

    def remove_override(self, name):
        for node in self.tree(TYPES).named("Override"):
            if (node.get("PartName") or "").lstrip("/").lower() == name.lower():
                self.splice(TYPES, [(node.start, node.end, "")])
                return

    def trash(self, part):
        data = self.parts[part]
        return re.fullmatch(r"\[trash\]/[0-9a-fA-F]{4}\.dat", part) and data[:4] == b"\xff" * 4 and not any(data[4:])

    def root_of(self, part):
        """The local name of the first tag; None: no XML; False: nobody can tell."""
        text = re.sub(r"^\ufeff?\s*(<\?.*?\?>\s*|<!--.*?-->\s*)*", "", self.parts[part][:65536].decode("utf-8", "replace"), flags=re.S)
        m = re.match(r"<(?:[^\s<>/!:]+:)?([^\s<>/!:]+)[\s/>]", text)
        kind = self.content_type(part) or ""
        return m[1] if m else None if kind and not kind.endswith(("/xml", "+xml")) else False

    def gone(self, kind, used=(), target=None):
        """None: no part of the file may be what is lost. Else why the cause stays."""
        if self.leads is None:
            self.leads, stack = collections.defaultdict(set), [""]
            while stack:
                for k, part, _, _ in self.links(stack.pop()).values():
                    if part and part not in self.leads:
                        stack.append(part)
                    if part:
                        self.leads[part].add(k)
        root, ending, stem = SIGNS[kind]
        unread = False
        for part in self.parts:
            if part in used or self.trash(part):
                continue
            top, type_, name = self.root_of(part), (self.content_type(part) or "").lower(), posixpath.basename(unquote(part)).lower()
            alone = part not in self.leads and not name.endswith(".rels") and part != TYPES
            plain = re.sub(r"[0-9]*(\.[^.]*)?$", "", name)
            likes = [ending and type_.endswith(ending.lower()), stem and plain == stem.lower() and not name.endswith(".rels"),
                     target and alone and name == posixpath.basename(unquote(target)).lower()]
            if root == "Properties":
                other = {"extended-properties": "custom-properties", "custom-properties": "extended-properties"}[kind]
                likes.append(top == root and other not in self.leads.get(part, ()))
            elif root:
                likes.append(top == root)
            elif kind == "customXml":
                likes.append(alone and top != "datastoreItem" and "customxmlproperties" not in type_
                             and ("customxml/" in part.lower() or type_ in ("", "application/xml", "text/xml")))
            else:
                likes.append(alone and type_.startswith("image/"))
            if any(likes):
                return "elsewhere"
            unread = unread or top is False
        return "unreadable" if unread else None

    def linked(self, kind):
        return [t for p in ["", *self.parts] for k, t, _, _ in self.links(p).values() if k == kind and t]

    # the order of the card: the package, the rest, the diagnosis again

    def run(self):
        if self.tree(TYPES) is None:
            return self.leave(36, TYPES, "", "unreadable")
        self.book = self.target("", "officeDocument")
        if not self.book or self.tree(self.book) is None:
            return self.leave(36, self.book or "", "", "unreadable")
        self.untyped()
        if self.rels_of(self.book) not in self.parts:
            return self.leave(33, self.book, "", "noWorkbookRelationships")
        self.sheet_links()
        self.missing_targets()
        self.read_sheets()
        self.unreadable()
        self.styles()
        self.sheet_names()
        self.names()
        self.strings()
        self.tables()
        for sheet, part in self.places:
            if part and self.is_worksheet(part):
                self.sheet(sheet, part)
        for part in sorted(self.parts):
            kind = self.content_type(part) or ""
            if kind.endswith("drawing+xml") and self.tree(part) is not None:
                self.drawing(part)
            elif kind.endswith("pivotCacheDefinition+xml") and self.tree(part) is not None:
                self.pivot_cache(part)
        self.chain()
        self.lost_properties()
        if self.recalculate:
            self.ask_recalculation()

    def untyped(self):
        for part, data in self.parts.items():
            if part == TYPES or self.content_type(part):
                continue
            cleaned = re.fullmatch(r"\[trash\]/[0-9a-fA-F]{4}\.dat", part) and data[:4] == b"\xff" * 4 and not any(data[4:])
            if not cleaned:
                self.leave(31, part, "", "noContentType")

    def unreadable(self):
        watched = [self.book, self.target(self.book, "styles"), self.target(self.book, "sharedStrings")]
        watched += [p for _, p in self.sheets]
        for part in filter(None, watched):
            if self.tree(part) is None:
                self.leave(36, part, "", "unreadable")

    def sheet_links(self):
        """33: one sheet without a part and one sheet part without an owner make a pair."""
        root, links = self.tree(self.book), self.links(self.book)
        nodes = [n for n in root.all("sheet") if n.parent.local == "sheets"]
        lost, owned = [], set()
        for node in nodes:
            name, identifier = node.related()
            if not identifier:
                continue
            found = links.get(identifier)
            if found and found[1]:
                owned.add(found[1])
                if " " in found[1]:
                    self.leave(33, self.book, node.get("name"), "spaceInPartName")
            else:
                lost.append((node, name, identifier, found))
        self.lost_ids = {i for _, _, i, _ in lost}
        orphans = [p for p in self.parts if self.content_type(p) == WORKSHEET_TYPE and p not in owned]
        others = [p for p in self.parts if p not in owned and p not in orphans and self.root_of(p) == "worksheet"]
        top = self.tree(self.rels_of(self.book))
        for node in nodes:
            if [n.get("Id") for n in top.named("Relationship")].count(node.related()[1]) > 1:
                self.leave(33, self.book, node.get("name"), "twoLinks")
        for node, name, identifier, found in lost:
            sheet = node.get("name")
            if len(lost) != 1 or len(orphans) != 1 or others:
                self.leave(33, self.book, sheet, "noSheetPart" if not orphans + others else "ambiguous")
                continue
            if not found and top.uri != RELATIONSHIPS:
                self.leave(33, self.book, sheet, "otherNames")
                continue
            part = orphans[0]
            if " " in part:
                self.leave(33, self.book, sheet, "spaceInPartName")
                continue
            self.lost_ids.clear()
            rels = self.rels_of(self.book)
            free = next((i for i, (k, t, _, _) in links.items() if t == part and k == "worksheet"), None)
            relative = posixpath.relpath(part, posixpath.dirname(self.book) or ".")
            if free:
                at = node.attributes[name]
                self.splice(self.book, [(at[1], at[2], attribute(free))])
                self.edit(33, "noticeable", self.book, sheet, identifier, free)
            elif found:
                at = found[2].attributes["Target"]
                before = at[0]
                self.splice(rels, [(at[1], at[2], attribute(relative))])
                self.edit(33, "noticeable", rels, sheet, before, relative)
            else:
                top = self.tree(rels)
                prefix = top.prefix + ":" if top.prefix else ""
                self.splice(rels, [(top.close_start, top.close_start, f'<{prefix}Relationship Id="{attribute(identifier)}" '
                                    f'Type="{R}/worksheet" Target="{attribute(relative)}"/>')])
                self.edit(33, "noticeable", rels, sheet, "", relative)

    def missing_targets(self):
        """32: only the links to a theme or to customXml that are not there go away; for the properties see below."""
        for rels in sorted(p for p in self.parts if p.endswith(".rels")):
            folder, name = posixpath.split(rels)
            source = posixpath.join(posixpath.dirname(folder), name[:-5]) if name != ".rels" else ""
            pieces, gone = [], []
            for identifier, (kind, part, node, written) in self.links(source).items():
                if part or (source == self.book and identifier in self.lost_ids):
                    continue
                if (node.get("Target") or "").startswith("#"):
                    continue
                if kind in PROPERTIES:
                    continue
                why = self.gone(kind, self.linked(kind), written) if kind in ("theme", "customXml") else None
                if why:
                    self.leave(32, rels, identifier, why)
                elif kind in ("theme", "customXml"):
                    pieces.append((node.start, node.end, ""))
                    gone.append(written)
                    self.edit(32, "alreadyLost", rels, identifier, node.get("Target"), "")
                else:
                    self.leave(32, rels, identifier, "noTarget")
            self.splice(rels, pieces)
            for written in gone:
                self.remove_override(written)

    def lost_properties(self):
        """32: they are no cause, but no copy is made with a link that leads nowhere: they go with another repair."""
        if not self.edits:
            return
        for rels in sorted(p for p in self.parts if p.endswith(".rels")):
            folder, name = posixpath.split(rels)
            source = posixpath.join(posixpath.dirname(folder), name[:-5]) if name != ".rels" else ""
            pieces, gone = [], []
            for identifier, (kind, part, node, written) in self.links(source).items():
                if kind in PROPERTIES and not part and (why := self.gone(kind, self.linked(kind), written)):
                    self.leave(32, rels, identifier, why)
                elif kind in PROPERTIES and not part:
                    pieces.append((node.start, node.end, ""))
                    gone.append(written)
                    self.edit(32, "none", rels, identifier, node.get("Target"), "")
            self.splice(rels, pieces)
            for written in gone:
                self.remove_override(written)

    def read_sheets(self):
        links = self.links(self.book)
        nodes = [n for n in self.tree(self.book).all("sheet") if n.parent.local == "sheets"]
        self.sheets = [(n.get("name") or "", (links.get(n.related()[1]) or (None, None))[1]) for n in nodes]
        self.places = list(self.sheets)     # `at` names a sheet as the source does, renamed or not
        self.sheet_ids = {n.get("sheetId"): i for i, n in enumerate(nodes)}
        seen = set()
        for name, _ in self.sheets:
            if name.casefold() in seen:
                self.leave(34, self.book, name, "sameName")
            seen.add(name.casefold())

    def is_worksheet(self, part):
        root = self.tree(part)
        return root is not None and root.local == "worksheet"

    # styles

    def styles(self):
        self.dxfs = None
        self.forms = None
        part = self.target(self.book, "styles")
        root = self.tree(part) if part else None
        if root is None:
            return
        groups = {k.local: k for k in root.kids}
        self.dxfs = len(groups["dxfs"].named("dxf")) if "dxfs" in groups else 0
        self.forms = len(groups["cellXfs"].named("xf")) if "cellXfs" in groups else 0
        pieces = []
        for node in groups["numFmts"].kids if "numFmts" in groups else ():
            code = node.get("formatCode") or ""
            if not open_quote(code):
                continue
            at, item = node.attributes["formatCode"], "numFmt " + (node.get("numFmtId") or "")
            ways = {code[:m.start()] + '"' + code[m.end():] for m in re.finditer(r'""(?=[^";])', code)}
            ways = {w for w in ways if not open_quote(w) and not stray_letters(w)}
            if len(ways) != 1:
                self.leave(3, part, item, "twoWays" if ways else "otherQuote")
                continue
            better = ways.pop()
            pieces.append((at[1], at[2], attribute(better)))
            self.edit(3, "noticeable", part, item, code, better)
        fonts = groups["fonts"].named("font") if "fonts" in groups else []
        main = self.main_size(groups, fonts)
        for i, font in enumerate(fonts):
            for node in font.named("name"):
                value = node.get("val") or ""
                if units(value) <= 31:
                    continue
                first = value.split(";")[0].strip()
                new = first if first and units(first) <= 31 else cut(value, 31)
                at = node.attributes["val"]
                pieces.append((at[1], at[2], attribute(new)))
                self.edit(9, "noticeable", part, f"font {i}", value, new)
            for node in font.named("sz"):
                value = node.get("val")
                if 1 <= number(value, -1) <= 409.55:
                    continue
                if main is None:
                    self.leave(10, part, f"font {i}", "noMainSize")
                    continue
                if value is None:
                    pieces.append(self.new_attribute(node, "val", main))
                else:
                    at = node.attributes["val"]
                    pieces.append((at[1], at[2], main))
                self.edit(10, "noticeable", part, f"font {i}", value or "", main)
        moves = []
        for i, node in enumerate(groups["dxfs"].kids if "dxfs" in groups else ()):
            order = in_order(node.kids, DXF_ORDER)
            if order != node.kids:
                moves.append((node, order))
                self.edit(25, "none", part, f"dxf {i}", names(node.kids), names(order))
        sizes = {}
        for name, item in (("fonts", "<font/>"), ("fills", '<fill><patternFill patternType="none"/></fill>'),
                           ("borders", "<border/>")):
            sizes[name] = len(groups[name].kids) if name in groups else 0
        for name in ("cellStyleXfs", "cellXfs"):
            for i, xf in enumerate(groups[name].named("xf") if name in groups else ()):
                for kind, key in (("fonts", "fontId"), ("fills", "fillId"), ("borders", "borderId")):
                    if number(xf.get(key)) >= max(1, sizes[kind]):
                        if why := self.gone("styles", [part]):
                            self.leave("K4", part, "", why)
                            continue
                        at = xf.attributes[key]
                        pieces.append((at[1], at[2], "0"))
                        self.edit("K4", "noticeable", part, f"{name} {i} {key}", at[0], "0")
        self.splice(part, pieces)
        self.reorder(part, moves)
        if (self.forms or "cellStyleXfs" in groups) and not any(x["cause"] == "K4" for x in self.left):
            for name, item in (("fonts", "<font/>"), ("fills", '<fill><patternFill patternType="none"/></fill>'),
                               ("borders", "<border/>")):
                if not sizes[name]:
                    self.add_list(part, name, item)

    def main_size(self, groups, fonts):
        """The size of the font of the style Normal (builtinId 0), or of the first font."""
        index = 0
        try:
            normal = next(s for s in groups["cellStyles"].kids if s.get("builtinId") == "0")
            index = int(groups["cellStyleXfs"].kids[int(normal.get("xfId"))].get("fontId") or 0)
        except (KeyError, StopIteration, IndexError, TypeError, ValueError):
            pass
        node = fonts[index].kid("sz") if index < len(fonts) else None
        value = node.get("val") if node else None
        return value if 1 <= number(value, -1) <= 409.55 else None

    def add_list(self, part, name, item):
        root = self.tree(part)
        p = root.prefix + ":" if root.prefix else ""
        inner = re.sub(r"<(/?)(\w)", rf"<\1{p}\2", f'<{name} count="1">{item}</{name}>')
        old = root.kid(name)
        if old:
            self.splice(part, [(old.start, old.end, inner)])
        else:
            after = [k for k in root.kids if k.local in STYLE_ORDER and STYLE_ORDER.index(k.local) < STYLE_ORDER.index(name)]
            at = after[-1].end if after else root.open_end
            self.splice(part, [(at, at, inner)])
        self.edit("K4", "noticeable", part, name, "", inner)

    @staticmethod
    def new_attribute(node, name, value):
        at = node.open_end - (2 if node.empty else 1)
        while node.source[at - 1].isspace():
            at -= 1
        return at, at, f' {name}="{attribute(value)}"'

    def reorder(self, part, moves):
        """moves: (parent before the other edits of this pass, children in their new order): the same bytes, moved."""
        for parent, order in moves:
            live = self.live(part, parent)
            kids = [live.kids[parent.kids.index(k)] for k in order]
            slots = live.kids
            self.splice(part, [(slot.start, slot.end, kid.raw) for slot, kid in zip(slots, kids) if slot is not kid])

    def live(self, part, node):
        """The same element after earlier edits: found by the way from the root."""
        way = []
        while node.parent:
            way.append(node.parent.kids.index(node))
            node = node.parent
        found = self.tree(part)
        for i in reversed(way):
            found = found.kids[i]
        return found

    # names of sheets, 8

    def sheet_names(self):
        root = self.tree(self.book)
        nodes = [n for n in root.all("sheet") if n.parent.local == "sheets"]
        taken = {n.casefold() for n, _ in self.sheets}
        # : [ ] have a meaning of their own in a formula, so the old name cannot be found there for certain
        if len(taken) != len(self.sheets) or any(units(n) > 31 and re.search(r"[:\[\]]", n) for n, _ in self.sheets):
            for name, _ in self.sheets:
                if units(name) > 31:
                    self.leave(8, self.book, name, "sameName" if len(taken) != len(self.sheets) else "unclearInFormula")
            return
        new = {}
        for name, _ in self.sheets:
            if units(name) > 31:
                short = short_name(name, taken)
                taken.add(short.casefold())
                new[name] = short
        if not new:
            return
        self.renamed_sheets = new
        pieces = []
        for node in nodes:
            if (name := node.get("name")) in new:
                at = node.attributes["name"]
                pieces.append((at[1], at[2], attribute(new[name])))
                self.edit(8, "noticeable", self.book, name, name, new[name])
        self.splice(self.book, pieces)
        table = {}
        for old, short in new.items():
            table[old.casefold()] = short
            table[decoded(old).casefold()] = short
        for part in sorted(self.parts):
            self.rename_in(part, table)
        self.sheets = [(new.get(n, n), p) for n, p in self.sheets]

    def rename_in(self, part, table):
        if part == "docProps/app.xml" or part.startswith("xl/externalLinks/") or part == TYPES:
            return
        if part.endswith("vbaProject.bin"):
            text = macro_text(self.parts[part])
            if text is None or any(old in text.casefold() for old in table):
                self.warnings.add("macro")
            return
        root = self.tree(part)
        if root is None:
            low = self.parts[part].lower()
            if any(old.encode(e) in low for old in table for e in ("utf-8", "utf-16-le")):
                self.leave(8, part, "", "unknownPlace")
            return
        queries = part.startswith("customXml/") or part == "xl/connections.xml" or part.startswith("xl/queryTables/")
        pieces = []
        for node in [root, *root.all()]:
            for name, (value, start, end, _, _) in node.attributes.items():
                new = self.rename_attribute(node, name, value, table)
                if new != value:
                    pieces.append((start, end, attribute(new)))
                    self.edit(8, "noticeable", part, f"{node.local}/@{name}", value, new)
                self.search(part, node, "@" + name, new, table, queries)
            if node.kids or node.empty:
                continue
            value = new = node.text
            source = node.local == "name" and node.parent and node.parent.local == "pivotSource"
            if node.local in FORMULA_ELEMENTS or source:
                new = renamed_source(value, table) if source else renamed(value, table)
                if new != value:
                    pieces.append((node.open_end, node.close_start, content(new)))
                    self.edit(8, "noticeable", part, self.place_of(part, node), value, new)
            self.search(part, node, node.local, new, table, queries)
        self.splice(part, pieces)

    def rename_attribute(self, node, name, value, table):
        if name in FORMULA_ATTRIBUTES:
            return renamed(value, table)
        if name == "sheet" and node.local in ("dataRef", "worksheetSource", "rangeSet") and not node.related()[1]:
            return table.get(value.casefold(), value)
        if name == "Target" and value.startswith("#") and node.local == "Relationship":
            new = renamed(unquote(value[1:]), table)
            if new != unquote(value[1:]):
                return "#" + (quote(new, safe="!$:'()") if "%" in value else new)
        return value

    def search(self, part, node, name, value, table, queries):
        """The old name that is still there: a warning where the card knows the place, no repair where it does not."""
        low = value.casefold()
        if not queries and (name in FORMULA_ELEMENTS or name[1:] in FORMULA_ATTRIBUTES) and computed_address(value):
            self.warnings.add("textInFormula")      # the name may stand in the cell: nobody can tell
        if not any(old in low for old in table):
            return
        if queries:
            self.warnings.add("query")
        elif name in FORMULA_ELEMENTS or name[1:] in FORMULA_ATTRIBUTES:
            if any(old in value[s:e].casefold() for k, s, e in lex(value) if k == "string" for old in table):
                self.warnings.add("textInFormula")
        elif name not in PLAIN_TEXT:
            self.leave(8, part, f"{node.local}/{name}", "unknownPlace")

    def place_of(self, part, node):
        """Where a formula stands, in words the list can show."""
        if node.local == "definedName":
            return "name " + (node.get("name") or "")
        cell = node.parent if node.parent and node.parent.local == "c" else None
        sheet = next((n for n, p in self.sheets if p == part), None)
        if cell is not None and sheet is not None:
            return f"{sheet}!{cell.get('r')}"
        return f"{node.parent.local}/{node.local}" if node.parent else node.local

    # defined names

    def names(self):
        root = self.tree(self.book)
        links = sum(1 for _ in root.all("externalReference"))
        holder = root.kid("definedNames")
        nodes = holder.named("definedName") if holder else []
        pieces, texts = [], {n: n.text for n in nodes}
        listed = [self.links(self.book).get(n.related()[1]) for n in root.all("externalReference")]
        for node in nodes:
            name, text, at = node.get("name") or "", texts[node], "name " + (node.get("name") or "")

            def write(new):
                if node.empty:
                    pieces.append((node.start, node.end, self.opened(node) + new + f"</{node.name}>"))
                else:
                    pieces.append((node.open_end, node.close_start, new))
            dead = 2 if not text else 15 if bad_address(text) else 37 if lost_link(text, links) else None
            if dead == 37 and (why := self.gone("externalLink", [x[1] for x in listed if x and x[1] and x[0] == "externalLink"])):
                self.leave(37, self.book, at, why)
                continue
            if dead:
                self.edit(dead, "alreadyLost", self.book, at, text, "#REF!")
                write("#REF!")
                continue
            new = text
            if any(k == "other" and text[s:e] == ";" and not inside_braces(text, s) for k, s, e in lex(text)):
                new = "".join("," if k == "other" and text[s:e] == ";" and not inside_braces(text, s) else text[s:e]
                              for k, s, e in lex(text))
                if not all(is_area(x) for x in split_areas(new)):
                    self.leave(30, self.book, at, "notAreas")
                    continue
                self.edit(30, "none", self.book, at, text, new)
            self.functions(new, self.book, at, "inName")
            bare = bare_references(new)
            if bare:
                self.localize(node, name, new, bare, nodes, texts, pieces)
            elif new != text:
                write(content(new))
        self.splice(self.book, pieces)

    def localize(self, node, name, text, bare, nodes, texts, pieces):
        """13: LibreOffice reads the address on the sheet of the formula, so every sheet gets a name of its own."""
        at = "name " + name
        if any("$" not in corner[0] or "$" not in corner[1:]
               for s, e in bare for corner in text[s:e].split(":")):
            return self.leave(13, self.book, at, "relative")
        word = re.compile(rf"(?i)(?<![\w.]){re.escape(name)}(?![\w.(])")
        if any(word.search(texts[n]) for n in nodes if n is not node):
            return self.leave(13, self.book, at, "usedInName")
        for part in self.parts:
            if part.endswith("vbaProject.bin"):
                macros = macro_text(self.parts[part])
                if macros is None or word.search(macros):
                    return self.leave(13, self.book, at, "usedInMacro")
        for _, part in self.sheets:
            if part and not self.is_worksheet(part):
                charts = [t for _, d, _, _ in self.links(part).values() if d for _, t, _, _ in self.links(d).values() if t]
                if any(self.tree(p) is not None and any(word.search(f.text) for f in self.tree(p).all("f")) for p in charts):
                    return self.leave(13, self.book, at, "usedOnChartsheet")

        def on(sheet):
            out, last = [], 0
            for s, e in bare:
                out += [text[last:s], sheet_prefix(sheet), text[s:e]]
                last = e
            return "".join([*out, text[last:]])
        own = node.get("localSheetId")
        if own is not None:
            new = on(self.sheets[int(own)][0])
            pieces.append((node.open_end, node.close_start, content(new)))
            return self.edit(13, "noticeable", self.book, at, text, new)
        have = {n.get("localSheetId") for n in nodes if (n.get("name") or "").casefold() == name.casefold()}
        out = []
        for i, (sheet, part) in enumerate(self.sheets):
            if not part or not self.is_worksheet(part) or str(i) in have:
                continue
            a, b, extra = self.new_attribute(node, "localSheetId", str(i))
            out.append(node.source[node.start:a] + extra + node.source[b:node.open_end] + content(on(sheet)) + f"</{node.name}>")
            self.edit(13, "noticeable", self.book, f"{at} on {sheet}", text, on(sheet))
        pieces.append((node.start, node.end, "".join(out)))

    @staticmethod
    def opened(node):
        return node.source[node.start:node.open_end - 2].rstrip() + ">"

    def functions(self, formula, part, at, why=""):
        """14 and "args" in one formula: the new text, None when nothing changes or it is left. `why`: the formula is not
        the plain one of a cell, and 14 stays."""
        if any(count == 1 for _, _, count in calls(formula, {"ROUND", "ROUNDUP", "ROUNDDOWN"})):
            self.leave("args", part, at, "noArgument")
        found = [c for c in calls(formula, {"FLOOR", "CEILING"}) if c[2] != 2]
        if not found:
            return None
        if why or any(count not in (1, 3) for _, _, count in found):
            self.leave(14, part, at, why or "argumentCount")
            return None
        out, last = [], 0
        for start, end, _ in found:
            out += [formula[last:start], "_xlfn." + formula[start:end].upper() + ".MATH"]
            last = end
        new = "".join([*out, formula[last:]])
        self.edit(14, "formula", part, at, formula, new)
        return new

    # texts

    def strings(self):
        """12 and 24 in the list of strings. `texts` keeps the source texts for the headings."""
        self.texts = []
        part = self.target(self.book, "sharedStrings")
        root = self.tree(part) if part else None
        if root is None:
            self.unknown_strings = bool(part)
            return
        self.unknown_strings = False
        if root.local != "sst" or any(n.uri != MAIN or n.local not in ("si", "extLst") for n in [*root.kids]) or root.uri != MAIN:
            self.no_list = "otherNames"
        pieces, long = [], {}
        for i, item in enumerate(root.named("si")):
            runs = item.named("r")
            empty = [r for r in runs[:-1] if not "".join(t.text for t in r.named("t"))]
            for run in empty:
                pieces.append((run.start, run.end, ""))
                self.edit(24, "none", part, f"string {i}", run.raw, "")
            whole = "".join(t.text for t in texts_of(item))
            self.texts.append(whole)
            if units(whole) > 32768:
                long[i] = whole
                pieces += [p for p in shortened(item, 32767)]
        if long:
            users = collections.defaultdict(lambda: collections.defaultdict(list))     # string: sheet: cells
            for sheet, page in self.places:
                for cell in self.tree(page).all("c") if page and self.tree(page) else ():
                    if cell.get("t") == "s" and cell.kid("v") and number(cell.kid("v").text, -1) in long:
                        users[int(cell.kid("v").text)][sheet].append(f"{sheet}!{cell.get('r')}")
            for i, whole in long.items():
                at = [", ".join(cells) for cells in users[i].values()] or [f"string {i}"]
                self.edit(12, "data", part, at[0], whole, cut(whole, 32767))
                if at[1:]:
                    self.edits[-1]["alsoAt"] = at[1:]
        self.splice(part, pieces)

    # tables

    def tables(self):
        """Tables that a sheet names in tableParts; the others do not count (K2, K9)."""
        self.named_tables = {}      # displayName, casefolded: its columns, casefolded
        self.of_sheet = collections.defaultdict(list)
        for _, part in self.sheets:
            if not part or not self.is_worksheet(part):
                continue
            links = self.links(part)
            for node in self.tree(part).all("tablePart"):
                table = (links.get(node.related()[1]) or (None, None))[1]
                root = self.tree(table) if table else None
                if root is None:
                    continue
                self.of_sheet[part].append(table)
                name = root.get("displayName") or ""
                columns = [c.get("name") or "" for c in root.all("tableColumn")]
                self.named_tables[name.casefold()] = [decoded(c).casefold() for c in columns]
                if looks_like_address(name):
                    self.leave("K9", table, name, "tableLikeCell")
                self.filters(table, root, name)

    def filters(self, part, root, where):
        moves, pieces = [], []
        for node in root.all("filters"):
            kids = node.kids
            order = in_order(kids, ["filter", "dateGroupItem"])
            blank = [k for k in kids if k.local == "filter" and not k.get("val")]
            if order != kids:
                self.edit(19, "none", part, where, names(kids), names(order))
                moves.append((node, order))
            if blank:
                self.edit(18, "none", part, where, blank[0].raw, 'blank="1"')
        for node, order in moves:
            self.reorder(part, [(node, order)])
        for node in self.tree(part).all("filters"):
            blank = [k for k in node.kids if k.local == "filter" and not k.get("val")]
            if blank:
                pieces += [(k.start, k.end, "") for k in blank]
                at = node.attributes.get("blank")
                pieces.append((at[1], at[2], "1") if at else self.new_attribute(node, "blank", "1"))
        self.splice(part, pieces)

    # one sheet

    def sheet(self, name, part):
        self.sections(name, part)
        self.small_sections(name, part)
        self.rules(name, part)
        self.filters_of_sheet(name, part)
        self.lists(name, part)
        self.order_of_cells(name, part)
        self.cells(name, part)
        for table in self.of_sheet[part]:
            self.headings(name, part, table)
            self.totals(name, part, table)

    def sections(self, name, part):
        root = self.tree(part)
        order = in_order(root.kids, SHEET_ORDER)
        if order != root.kids:
            self.edit("K3", "none", part, name, names(root.kids), names(order))
            self.reorder(part, [(root, order)])

    def small_sections(self, name, part):
        root, pieces, moves = self.tree(part), [], []
        pr = root.kid("sheetPr")
        if pr:
            order = in_order(pr.kids, ["tabColor", "outlinePr", "pageSetUpPr"])
            if order != pr.kids:
                self.edit(23, "none", part, name, names(pr.kids), names(order))
                moves.append((pr, order))
        for pane in root.all("pane"):
            first, state = address(pane.get("topLeftCell")), pane.get("state") or ""
            x, y = int(number(pane.get("xSplit"))), int(number(pane.get("ySplit")))
            if state.startswith("frozen") and first and (first[0] <= x or first[1] <= y):
                at, new = pane.attributes["topLeftCell"], f"{letters_of(x + 1)}{y + 1}"
                pieces.append((at[1], at[2], new))
                self.edit(16, "none", part, name, at[0], new)
        for node in (root.kid("headerFooter") or root).kids if root.kid("headerFooter") else ():
            if units(node.text) > 255:
                new = cut_header(node.text)
                pieces.append((node.open_end, node.close_start, content(new)))
                self.edit(11, "data", part, f"{name}: {node.local}", node.text, new)
        merges = root.kid("mergeCells")
        if merges:
            seen, areas = {}, []
            for node in merges.kids:
                ref = node.get("ref") or ""
                ends = [address(x) for x in ref.split(":")]
                if not all(ends):
                    continue
                box = (*ends[0], *ends[-1])
                if box in seen:
                    pieces.append((node.start, node.end, ""))
                    self.edit(22, "none", part, f"{name}!{ref}", ref, "")
                    seen[box] += 1
                    continue
                if any(box[0] <= b[2] and b[0] <= box[2] and box[1] <= b[3] and b[1] <= box[3] for b in areas):
                    self.leave(22, part, f"{name}!{ref}", "partialOverlap")
                seen[box] = 1
                areas.append(box)
            if len(areas) != len(merges.kids) and "count" in merges.attributes and any(n > 1 for n in seen.values()):
                at = merges.attributes["count"]
                pieces.append((at[1], at[2], str(len(merges.kids) - sum(n - 1 for n in seen.values()))))
        self.splice(part, pieces)
        self.reorder(part, moves)

    def rules(self, name, part):
        root, pieces = self.tree(part), []
        for block in root.named("conditionalFormatting"):
            where = f"{name}!{block.get('sqref')}"
            if not block.kids:
                pieces.append((block.start, block.end, ""))
                self.edit(26, "none", part, where, block.raw, "")
            for rule in block.named("cfRule"):
                form = rule.get("dxfId")
                if (form is not None and self.dxfs is not None and rule.get("type") not in ("colorScale", "dataBar", "iconSet")
                        and number(form, -1) >= self.dxfs):
                    if why := self.gone("styles", [self.target(self.book, "styles")]):
                        self.leave(1, part, name, why)
                        continue
                    at = rule.attributes["dxfId"]
                    pieces.append((at[3], at[4], ""))
                    self.edit(1, "alreadyLost", part, where, f'dxfId="{form}"', "")
                for node in rule.named("formula"):
                    self.other_formula(node, part, where)
        for check in root.all("dataValidation"):
            if check.uri != root.uri:
                continue
            where = f"{name}!{check.get('sqref')}"
            for node in check.kids:
                text = node.text
                if node.local not in ("formula1", "formula2"):
                    continue
                if any(k == "error" and text[a:b + 1] == "#REF!!" for k, a, b in lex(text)):
                    if not text.startswith("#REF!!") or "!" in text[6:] or not is_area(text[6:]):
                        self.leave(29, part, where, "insideFormula")
                        continue
                    pieces.append((node.open_end, node.close_start, "#REF!"))
                    self.edit(29, "alreadyLost", part, where, text, "#REF!")
                    continue
                tokens = lex(text)
                if any(k == "bracket" and i and tokens[i - 1][0] == "word" for i, (k, _, _) in enumerate(tokens)):
                    m = re.fullmatch(r"([^\W\d][\w.]*)\[((?:[^\[\]'#@]|'.)+)\]", text)
                    known = self.named_tables.get(m[1].casefold()) if m else None
                    if known and decoded(re.sub(r"'(.)", r"\1", m[2])).casefold() in known:
                        new = 'INDIRECT("' + text.replace('"', '""') + '")'
                        pieces.append((node.open_end, node.close_start, content(new)))
                        self.edit(17, "noticeable", part, where, text, new)
                    else:
                        self.leave(17, part, where, "noSuchTable" if m else "notOneColumn")
                    continue
                self.other_formula(node, part, where)
        self.splice(part, pieces)

    def other_formula(self, node, part, where):
        """A formula of a rule or of a validation: neither 14 nor 15 is repaired."""
        if bad_address(node.text):
            return self.leave(15, part, where, "inRule")
        self.functions(node.text, part, where, "inRule")

    def filters_of_sheet(self, name, part):
        root = self.tree(part)
        if root.kid("autoFilter"):
            self.filters(part, root, f"{name}!{root.kid('autoFilter').get('ref')}")

    def lists(self, name, part):
        """7: a list of controls or of sparklines with nothing in it goes away with what wrapped only it."""
        pieces = []
        for node in self.tree(part).all("controls", "sparklineGroups"):
            if node.kids:
                continue
            gone = node
            while gone.parent.parent and len(gone.parent.kids) == 1 and gone.parent.local in ("ext", "extLst", "Choice", "AlternateContent"):
                gone = gone.parent
            pieces.append((gone.start, gone.end, ""))
            self.edit(7, "none", part, f"{name}: {node.local}", gone.raw, "")
        self.splice(part, pieces)

    def order_of_cells(self, name, part):
        data = self.tree(part).kid("sheetData")
        last_row, moves = 0, []
        for row in data.kids if data else ():
            line = int(number(row.get("r"), last_row + 1))
            if line <= last_row:
                self.leave(35, part, f"{name}!{line}:{line}", "rowOrder")
            last_row = max(last_row, line)
            cells = [(address(c.get("r")) or (0, 0))[0] for c in row.kids]
            known = [c for c in cells if c]
            if known == sorted(set(known)):
                continue
            where = f"{name}!{line}:{line}"
            if len(set(known)) != len(known):
                self.leave(35, part, where, "repeated")
            elif len(known) != len(cells):
                self.leave(35, part, where, "noAddress")
            elif any(f.get("t") in ("shared", "array") for f in row.all("f")):
                self.leave(35, part, where, "sharedFormula")
            else:
                order = [k for _, k in sorted(zip(cells, row.kids), key=lambda x: x[0])]
                moves.append((row, order))
                self.edit(35, "none", part, where, " ".join(c.get("r") for c in row.kids), " ".join(c.get("r") for c in order))
        self.reorder(part, moves)

    def cells(self, name, part):
        pieces = []
        data = self.tree(part).kid("sheetData")
        headings = {ref for table in self.of_sheet[part] for ref, _ in self.heading_cells(table)}
        arrays = [box for f in (data.all("f") if data else ()) if f.get("t") in ("array", "dataTable")
                  and all(box := [address(x) for x in (f.get("ref") or "").split(":")])]
        for cell in data.all("c") if data else ():
            f, v, text = cell.kid("f"), cell.kid("v"), cell.kid("is")
            kind, value, where = cell.get("t") or "n", v.text if v else "", f"{name}!{cell.get('r')}"
            place, group = address(cell.get("r")), f.get("t") if f is not None else None
            why = {"shared": "sharedFormula", "array": "arrayFormula", "dataTable": "dataTable"}.get(group, "")
            if self.forms is not None and number(cell.get("s")) >= max(1, self.forms):
                self.leave("K5", part, where, "cellStyle")
            if text is not None and units(whole := "".join(t.text for t in texts_of(text))) > 32767:
                self.edit(12, "data", part, where, whole, cut(whole, 32767))
                pieces += shortened(text, 32767)
            is_lost = kind == "s" and value and not self.unknown_strings and (self.no_list or number(value, -1) >= len(self.texts))
            if is_lost and not self.no_list:
                part_of_strings = self.target(self.book, "sharedStrings")
                self.no_list = self.gone("sharedStrings", [part_of_strings] if part_of_strings else []) or False
            if is_lost and self.no_list:
                self.leave("K1", part, name, self.no_list)
                continue
            if is_lost:
                if f is None and cell.get("r") in headings:
                    continue            # K2 writes the whole cell
                if place and any(b[0][0] <= place[0] <= b[-1][0] and b[0][1] <= place[1] <= b[-1][1] for b in arrays):
                    self.leave("K1", part, where, "arrayFormula")
                    continue
                at = cell.attributes["t"]
                pieces.append((at[3], at[4], ""))
                if f is None:
                    self.edit("K1", "alreadyLost", part, where, value, "")
                    pieces.append((cell.open_end, cell.close_start, ""))
                    continue
                # Excel works the value out again; the formula may have a cause of its own
                self.edit("K1", "none", part, where, value, "")
                pieces.append((v.start, v.end, ""))
                self.recalculate = True
                kind, value, v = "", "", None
            if f is not None and f.text and f.get("t") == "shared" and names_sheet(f.text):
                self.leave("K10", part, where, "sharedFormula")
            if f is not None and bad_address(f.text):
                if f.get("t") in ("shared", "array", "dataTable"):
                    self.leave(15, part, where, "sharedFormula" if f.get("t") == "shared" else "arrayFormula")
                elif not value or kind == "e":
                    self.leave(15, part, where, "noValue")
                else:
                    self.edit(15, "formula", part, where, f.text, value)
                    pieces.append((f.start, f.end, ""))
                    self.formula_gone = True
                continue
            new = self.functions(f.text, part, where, why) if f is not None and f.text else None
            if new is not None:
                pieces.append((f.open_end, f.close_start, content(new)))
                if v:
                    pieces.append((v.start, v.end, ""))
                if kind and (at := cell.attributes.get("t")):
                    pieces.append((at[3], at[4], ""))
                self.recalculate = True
                continue
            if kind == "n" and value and not NUMBER.fullmatch(value):
                if value.strip().lstrip("+-").lower() not in NOT_NUMBERS:
                    self.leave(4, part, where, "otherText")
                elif f is not None:
                    self.edit(4, "none", part, where, value, "")
                    pieces.append((v.start, v.end, ""))
                    self.recalculate = True
                else:
                    self.edit(4, "data", part, where, value, "#NUM!")
                    at = cell.attributes.get("t")
                    pieces.append((at[1], at[2], "e") if at else self.new_attribute(cell, "t", "e"))
                    pieces.append((v.open_end, v.close_start, "#NUM!"))
        self.splice(part, pieces)

    def heading_cells(self, table):
        """(address, name of the column) of every heading."""
        root = self.tree(table)
        ends = [address(x) for x in (root.get("ref") or "").split(":")]
        if not all(ends) or number(root.get("headerRowCount"), 1) <= 0:
            return []
        return [(f"{letters_of(ends[0][0] + i)}{ends[0][1]}", c.get("name") or "") for i, c in enumerate(root.all("tableColumn"))]

    def headings(self, name, part, table):
        if self.tree(part).kid("sheetData") is None:
            self.leave("K2", part, name, "noCells")
            return
        for ref, wanted in self.heading_cells(table):
            at, line = address(ref)
            data = self.tree(part).kid("sheetData")
            row = next((r for r in data.kids if r.get("r") == str(line)), None)
            cell = next((c for c in row.kids if c.get("r") == ref), None) if row else None
            f, v, text = (cell.kid(k) for k in ("f", "v", "is")) if cell else (None, None, None)
            kind = cell.get("t") if cell else None
            found = v.text if v else ""
            if kind == "s" and found:
                found = self.texts[int(found)] if int(found) < len(self.texts) else ""
            elif kind == "inlineStr" and text:
                found = "".join(t.text for t in texts_of(text))
            where = f"{name}!{ref}"
            is_same = found and same_heading(found, wanted)
            if f is not None:
                # only the name of the column is right there (116-a, b, c); the formula is not ours to take away
                if not (is_same and kind == "str"):
                    self.leave("K2", part, where, "formula")
                continue
            # a number is no heading, not even an equal one (116-d); a logical value and an error: not known
            is_number = found and kind in (None, "n")
            if found and (kind in ("b", "e") or is_same and not is_number):
                continue
            p = data.prefix + ":" if data.prefix else ""
            space = ' xml:space="preserve"' if wanted != wanted.strip() else ""
            inner = f"<{p}is><{p}t{space}>{content(wanted)}</{p}t></{p}is>"
            fresh = f'<{p}c r="{ref}" t="inlineStr">{inner}</{p}c>'
            if cell:
                pieces = []
                if (t := cell.attributes.get("t")):
                    pieces.append((t[1], t[2], "inlineStr"))
                    head = cell.source[cell.start:t[1]] + "inlineStr" + cell.source[t[2]:cell.open_end]
                else:
                    a, b, extra = self.new_attribute(cell, "t", "inlineStr")
                    head = cell.source[cell.start:a] + extra + cell.source[b:cell.open_end]
                if cell.empty:
                    head = head[:-2].rstrip() + ">"
                self.splice(part, [(cell.start, cell.end, head + inner + f"</{cell.name}>")])
            elif row:
                later = next((c for c in row.kids if (address(c.get("r")) or (0,))[0] > at), None)
                if row.empty:
                    self.splice(part, [(row.start, row.end, self.opened(row) + fresh + f"</{row.name}>")])
                else:
                    spot = later.start if later else row.close_start
                    self.splice(part, [(spot, spot, fresh)])
            else:
                later = next((r for r in data.kids if number(r.get("r")) > line), None)
                fresh = f'<{p}row r="{line}">{fresh}</{p}row>'
                if data.empty:
                    self.splice(part, [(data.start, data.end, self.opened(data) + fresh + f"</{data.name}>")])
                else:
                    spot = later.start if later else data.close_start
                    self.splice(part, [(spot, spot, fresh)])
            self.edit("K2", "noticeable", part, where, found, wanted)

    def totals(self, name, part, table):
        """20: a formula in the totals row that the table does not describe."""
        root = self.tree(table)
        ends = [address(x) for x in (root.get("ref") or "").split(":")]
        if not all(ends) or number(root.get("totalsRowCount")) <= 0:
            return
        line, pieces = ends[-1][1], []
        cells = {c.get("r"): c for c in self.tree(part).kid("sheetData").all("c")}
        for i, column in enumerate(root.all("tableColumn")):
            cell = cells.get(f"{letters_of(ends[0][0] + i)}{line}")
            f = cell.kid("f") if cell else None
            if f is None or column.get("totalsRowFunction"):
                continue
            text, title = f.text, column.get("name") or ""
            known = column.kid("totalsRowFormula")
            if not text or f.get("t") in ("shared", "array", "dataTable") or known and known.text != text:
                self.leave(20, table, f"{name}!{cell.get('r')}", "otherFormula" if known else "groupFormula" if f.get("t") else "noText")
                continue
            m = re.fullmatch(r"(?i)SUBTOTAL\((\d+),(?:([^\W\d][\w.]*)?)\[((?:[^\[\]']|'.)+)\]\)", text)
            own = m and (not m[2] or m[2].casefold() == (root.get("displayName") or "").casefold())
            own = own and same_heading(re.sub(r"'(.)", r"\1", m[3]), title)
            kind = SUBTOTALS.get(int(m[1])) if own else None
            pieces.append(self.new_attribute(column, "totalsRowFunction", kind or "custom"))
            where = f"{name}!{cell.get('r')}"
            if kind:
                self.edit(20, "none", table, where, "", kind)
                continue
            p = column.prefix + ":" if column.prefix else ""
            inner = f"<{p}totalsRowFormula>{content(text)}</{p}totalsRowFormula>"
            self.edit(20, "none", table, where, "", "custom: " + text)
            if known:
                continue
            calculated = column.kid("calculatedColumnFormula")
            if column.empty:
                a, _, extra = pieces.pop()
                pieces.append((a, column.end, extra + ">" + inner + f"</{column.name}>"))
            else:
                spot = calculated.end if calculated else column.open_end
                pieces.append((spot, spot, inner))
        self.splice(table, pieces)

    # drawings and pivots

    def drawing(self, part):
        pieces = []
        for number_, anchor in enumerate(self.tree(part).kids, 1):
            if not anchor.local.endswith("Anchor"):
                continue
            if all(k.local in ("from", "to", "ext", "pos", "clientData") for k in anchor.kids):
                pieces.append((anchor.start, anchor.end, ""))
                self.edit(5, "alreadyLost", part, f"anchor {number_}", anchor.raw, "")
                continue
            for group in [g for g in anchor.all("grpSp") if g.uri == XDR]:
                wrong = [k for k in group.kids if k.local in ("grpSpPr", "nvGrpSpPr")]
                wrong += [k for h in group.named("nvGrpSpPr") for k in h.kids if k.local in ("cNvPr", "cNvGrpSpPr")]
                for node in (k for k in wrong if k.uri == A):
                    new = (group.prefix + ":" if group.prefix else "") + node.local
                    pieces.append((node.start + 1, node.start + 1 + len(node.name), new))
                    if not node.empty:
                        pieces.append((node.close_start + 2, node.close_start + 2 + len(node.name), new))
                    self.edit(27, "none", part, f"anchor {number_}", node.name, new)
        self.splice(part, pieces)

    def pivot_cache(self, part):
        pieces = []
        for field in self.tree(part).all("cacheField"):
            items, where = field.kid("sharedItems"), "field " + (field.get("name") or "")
            if items is None:
                continue
            for node in items.named("e"):
                word = node.get("v") or ""
                if word in ERRORS:
                    continue
                if word in FOREIGN_ERRORS:
                    at = node.attributes["v"]
                    pieces.append((at[1], at[2], FOREIGN_ERRORS[word]))
                    self.edit(21, "none", part, where, word, FOREIGN_ERRORS[word])
                else:
                    self.leave(21, part, where, "unknownError")
            new = flags(items)
            if new is None:
                continue
            if new == "mixed":
                self.leave(6, part, where, "otherTypes")
                continue
            drop = [a for n, a in items.attributes.items() if re.fullmatch(r"contains\w+|min\w+|max\w+", n)]
            pieces += [(a[3], a[4], "") for a in drop]
            if new:
                a, b, _ = self.new_attribute(items, "", "")
                pieces.append((a, b, "".join(f' {k}="{v}"' for k, v in new)))
            old = " ".join(f'{n}="{a[0]}"' for n, a in items.attributes.items() if a in drop)
            self.edit(6, "none", part, where, old, " ".join(f'{k}="{v}"' for k, v in new))
        self.splice(part, pieces)

    # calculation

    def chain(self):
        """K8 in the source; the chain goes away when a cell loses its formula."""
        part = self.target(self.book, "calcChain")
        if not part or self.tree(part) is None:
            return
        source = Source(self)
        current = None
        for node in self.tree(part).named("c"):
            current = node.get("i") or current
            place = source.formulas.get(current)
            if place is not None and not place(node.get("r")):
                self.leave("K8", part, f"{node.get('r')} of sheet {current}", "noFormula")
        if self.formula_gone:
            rels = self.rels_of(self.book)
            node = next(n for k, t, n, _ in self.links(self.book).values() if t == part)
            self.splice(rels, [(node.start, node.end, "")])
            self.remove_override(part)
            del self.parts[part]
            self.removed.append(part)

    def ask_recalculation(self):
        root = self.tree(self.book)
        node = root.kid("calcPr")
        if node is None:
            before = [k for k in root.kids if k.local in WORKBOOK_ORDER and WORKBOOK_ORDER.index(k.local) < WORKBOOK_ORDER.index("calcPr")]
            p = root.prefix + ":" if root.prefix else ""
            self.splice(self.book, [(before[-1].end, before[-1].end, f'<{p}calcPr fullCalcOnLoad="1"/>')])
        elif node.get("fullCalcOnLoad") not in ("1", "true"):
            at = node.attributes.get("fullCalcOnLoad")
            self.splice(self.book, [(at[1], at[2], "1") if at else self.new_attribute(node, "fullCalcOnLoad", "1")])


class Source:
    """Cells with a formula in the source, per sheetId; an array covers its whole ref."""
    def __init__(self, repair):
        self.formulas = {}
        for identifier, i in repair.sheet_ids.items():
            _, part = repair.sheets[i]
            data = repair.source.get(part)
            try:
                root = parse(data.decode("utf-8")) if data else None
            except (UnicodeDecodeError, ValueError):
                root = None
            if root is None:
                continue
            single, boxes = set(), []
            for f in root.all("f"):
                if f.parent.local != "c":
                    continue
                single.add(f.parent.get("r"))
                if f.get("t") == "array" and f.get("ref"):
                    ends = [address(x) for x in f.get("ref").split(":")]
                    boxes.append((*ends[0], *ends[-1]))

            def has(ref, single=single, boxes=boxes):
                c, r = address(ref) or (0, 0)
                return ref in single or any(b[0] <= c <= b[2] and b[1] <= r <= b[3] for b in boxes)
            self.formulas[identifier] = has


def names(nodes):
    return " ".join(n.local for n in nodes)


def in_order(kids, order):
    """The children in the order of the schema; an element the schema of this list lacks stays behind its neighbour."""
    out, last = [], -1
    for i, kid in enumerate(kids):
        last = order.index(kid.local) if kid.local in order else last
        out.append((last, i, kid))
    return [k for _, _, k in sorted(out, key=lambda x: x[:2])]


def open_quote(code):
    return format_rest(code) is None


def stray_letters(code):
    rest = re.sub(r"(?i)general|am/pm|a/p|e[+-]|[ymdhsbgnea]", "", format_rest(code) or "")
    return bool(re.search(r"[^\W\d_]", rest))


def format_rest(code):
    """A number format without its texts, or None when a text is not closed."""
    out, i, quoted = [], 0, False
    while i < len(code):
        c = code[i]
        if quoted:
            quoted = c != '"'
        elif c == '"':
            quoted = True
        elif c in "\\_*":
            i += 1
        elif c == "[" and "]" in code[i:]:
            i = code.index("]", i)
        else:
            out.append(c)
        i += 1
    return None if quoted else "".join(out)


def inside_braces(formula, at):
    depth = 0
    for kind, start, end in lex(formula):
        if start >= at:
            return depth > 0
        if kind == "other":
            depth += (formula[start:end] == "{") - (formula[start:end] == "}")
    return False


def split_areas(formula):
    out, last = [], 0
    for kind, start, end in lex(formula):
        if kind == "other" and formula[start:end] == ",":
            out.append(formula[last:start])
            last = end
    return [*out, formula[last:]]


def is_area(text):
    m = re.fullmatch(r"(?:'(?:[^']|'')+'!|[\w.]+!)?(\S+)", text)
    if not m:
        return False
    corners = m[1].split(":")
    whole = len(corners) == 2 and (all(re.fullmatch(r"\$?[A-Za-z]{1,3}", c) for c in corners)
                                   or all(re.fullmatch(r"\$?\d{1,7}", c) for c in corners))
    return len(corners) <= 2 and (whole or all(map(address, corners)))


def allowed_name(name):
    """The name without what Excel takes in no name of a sheet."""
    name = "".join("_" if c in ":\\/?*[]" else " " if ord(c) < 32 or 127 <= ord(c) <= 159 or ord(c) & 0xFFFE == 0xFFFE else c for c in name)
    # after the characters: a new "_" may complete such a record
    return re.sub(r"_[xX][0-9A-Fa-f]{4}_", " ", name)


def short_name(name, taken):
    base, number_ = cut(allowed_name(name), 31).rstrip(" '").lstrip("'"), 2
    if not base.strip():
        base = "Sheet"
    short = base
    while short.casefold() in taken:
        tail = f" ({number_})"
        short = cut(base, 31 - len(tail)).rstrip(" ") + tail
        number_ += 1
    return short


HEADER_CODE = re.compile(r'&(?:"[^"]*"|K(?:[0-9A-Fa-f]{6}|\d\d[+-]\d{3})|\d+|.)|_x[0-9A-Fa-f]{4}_|.', re.S)


def cut_header(text):
    total, end = 0, 0
    for m in HEADER_CODE.finditer(text):
        total += units(m[0])
        if total > 255:
            break
        end = m.end()
    return text[:end]


def texts_of(item):
    """The visible texts of a string: its own t, or the t of its runs; phonetic runs are not shown."""
    return [*item.named("t"), *(t for r in item.named("r") for t in r.named("t"))]


def shortened(item, limit):
    left, pieces = limit, []
    for node in texts_of(item):
        text = node.text
        kept = cut(text, left)
        if kept != text:
            run = node.parent if node.parent.local == "r" else None
            if run and not kept:
                pieces.append((run.start, run.end, ""))
            else:
                pieces.append((node.open_end, node.close_start, content(kept)))
                # a space the cut has put at the end: a reader may drop it without the attribute
                if kept[-1:] in (" ", "\t", "\n", "\r") and node.get("xml:space") != "preserve":
                    at = node.attributes.get("xml:space")
                    pieces.append((at[1], at[2], "preserve") if at else Repair.new_attribute(node, "xml:space", "preserve"))
            left = 0
        else:
            left -= units(text)
    return pieces


def flags(items):
    """6: None when the flags agree with the list, "mixed" when the card does not recompute them, else the new ones."""

    def on(name, default="0"):
        return items.get(name, default) in ("1", "true")
    kinds = {k.local for k in items.kids}
    if on("containsDate") and (items.get("minValue") or items.get("maxValue")):
        # Excel writes only the dates of such a field (107-a and 133-b against 95-a); with a list of values this does
        # not help (135-a), and a list without dates is counted anew below
        if not kinds:
            return [(n, items.get(n)) for n in items.attributes if re.fullmatch(r"contains\w+|min\w+|max\w+", n)
                    and n not in ("containsNumber", "containsInteger", "minValue", "maxValue")]
        wrong = True
    elif not kinds:
        return None
    else:
        wrong = False
    strings = on("containsString", "1")
    wrong |= not on("containsSemiMixedTypes", "1") and (strings or on("containsBlank"))
    wrong |= on("containsMixedTypes") and not strings and not on("containsDate")
    values = [n.get("v") or "" for n in items.named("n")]
    wrong |= on("containsNumber") and not on("containsInteger") and bool(values) and all(number(v, 0.5).is_integer() for v in values)
    if not wrong:
        return None
    if not kinds <= {"s", "n", "m"}:
        return "mixed"
    out = []
    if "s" not in kinds:
        out += [] if "m" in kinds else [("containsSemiMixedTypes", "0")]
        out.append(("containsString", "0"))
    if "m" in kinds:
        out.append(("containsBlank", "1"))
    if {"s", "n"} <= kinds:
        out.append(("containsMixedTypes", "1"))
    if "n" in kinds:
        out.append(("containsNumber", "1"))
        if all(number(v, 0.5).is_integer() for v in values):
            out.append(("containsInteger", "1"))
        out += [("minValue", min(values, key=float)), ("maxValue", max(values, key=float))]
    return out


# ------------------------------------------------------------------ answers

def read(path):
    with zipfile.ZipFile(path) as z:
        return {i.filename: z.read(i) for i in z.infolist() if not i.is_dir()}


def main(arguments):
    if len(arguments) < 2 or arguments[0] not in ("plan", "count"):
        sys.exit(__doc__)
    for path in arguments[1:]:
        try:
            r = Repair(read(path))
        except (zipfile.BadZipFile, OSError) as error:
            print(json.dumps({"book": posixpath.basename(path), "error": type(error).__name__}))
            continue
        fixed, left = (dict(sorted(collections.Counter(x["cause"] for x in y).items())) for y in (r.edits, r.left))
        answer = {"copy": bool(r.edits) and not r.left, "edits": fixed, "left": left}
        if arguments[0] == "plan":
            again = Repair(r.parts)
            answer = {"book": posixpath.basename(path), **answer, "edits": [
                {k: v if len(v) < 300 else f"{len(v)} characters" for k, v in e.items()} for e in r.edits], "left": r.left,
                "warnings": sorted(r.warnings), "recalculate": r.recalculate, "removed": r.removed,
                "again": [len(again.edits), len(again.left)] if answer["copy"] else None}
        print(json.dumps(answer, ensure_ascii=False))


if __name__ == "__main__":
    main(sys.argv[1:])
