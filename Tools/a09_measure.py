#!/usr/bin/env python3
"""Corpus measurement for techcard A-09 ("Excel may not open this workbook", release 1.1). Dev tool only, read-only.

Each rule is an exact test of the file; what it means and what Excel answered is in the card, by the same number. A rule
with "w" is a wider form that the card rejects: it is counted to show why.

  python3 -I Tools/a09_measure.py measure <folder or book>... [--jobs N]   # numbers of rules and counters only
  python3 -I Tools/a09_measure.py books <folder or book>...                # with file names: public books only

`measure` prints no names and no content, of files, sheets or parts, not in an error either. Books are read in place and
nothing is written. A book is taken for untrusted: no part with a DTD is read, no part above MAX_PART.
"""
import bisect
import collections
import pathlib
import posixpath
import re
import sys
import time
import unicodedata
import warnings
import xml.etree.ElementTree as ET
import zipfile
from concurrent.futures import ProcessPoolExecutor
from urllib.parse import unquote

MAX_PART = 6 << 30
MAX_TREE = 256 << 20  # parts read whole: everything but sheets and shared strings
SUFFIXES = {".xlsx", ".xlsm", ".xltx", ".xltm"}

MAIN = {"http://schemas.openxmlformats.org/spreadsheetml/2006/main", "http://purl.oclc.org/ooxml/spreadsheetml/main"}
RELS = {
    "http://schemas.openxmlformats.org/officeDocument/2006/relationships",
    "http://purl.oclc.org/ooxml/officeDocument/relationships",
}
XDR = {
    "http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing",
    "http://purl.oclc.org/ooxml/drawingml/spreadsheetDrawing",
}
DRAWING = {"http://schemas.openxmlformats.org/drawingml/2006/main", "http://purl.oclc.org/ooxml/drawingml/main"}

# number: what it finds (the order is that of the card; 1-27 are the causes of docs/spikes/2026.12_broken_books_causes)
RULES = {
    "1": "cfRule/@dxfId not below the number of dxf",
    "2": "definedName without text",
    "3": "number format with an open quote",
    "3w": "  wider: a letter outside quotes",
    "4": "numeric cell whose v is not a number",
    "5": "drawing anchor without an object",
    "6": "pivot cache: flags of types against the types",
    "6w": "  wider: containsMixedTypes without text but with dates",
    "7": "empty controls or sparklineGroups",
    "8": "sheet name above 31 characters",
    "9": "font name above 31 characters",
    "10": "font size outside 1-409.55",
    "11": "header or footer above 255 characters",
    "12": "text above 32,768 characters",
    "13": "name with a cell reference without a sheet",
    "14": "FLOOR or CEILING without exactly two arguments",
    "15": "a word with $ that is no reference",
    "16": "frozen pane scrolled into its own heading",
    "17": "data validation with a reference to a table",
    "18": "empty value in a filter list",
    "19": "date group before a value in a filter list",
    "20": "formula in a totals row, column without totalsRowFunction",
    "20w": "  wider: text in a totals row, column without totalsRowLabel",
    "21": "unknown error value in a pivot cache",
    "22": "merged ranges overlap",
    "23": "order inside sheetPr",
    "24": "empty text run, not the last",
    "24w": "  wider: empty text run, the last",
    "25": "order inside dxf",
    "26": "conditionalFormatting without rules",
    "27": "group of shapes in the wrong namespace",
    "28": "name with $#REF!.",
    "29": "data validation with #REF!!",
    "30": "name with ; between ranges",
    "31": "part without a content type, trash items aside",
    "32": "relationship to a missing part",
    "33": "sheet without a part",
    "33w": "  wider: sheet with an empty r:id",
    "34": "two sheets with one name",
    "35": "cells or rows out of order",
    "36": "XML of the workbook, a sheet, styles, strings or a table is broken",
    "37": "name with a link the workbook does not have (A-08.lostLinks finds it)",
    "K1": "cell with a shared string that is not in the list",
    "K2": "empty heading of a table column",
    "K2t": "heading cell with another text or a number",
    "K3": "order of the sections of a sheet",
    "K4": "format with a font, fill or border that is not in the list",
    "K5": "cell with a format that is not in the list",
    "K8": "calculation chain with a cell that has no formula",
    "K9": "table named like the address of a cell",
    "K10": "shared formula with a reference to a sheet",
    "S1": "no sheet in the workbook",
    "S2": "all sheets are hidden",
    "P1": "pivot table with column fields whose headings start in the third row or later",
    "P2": "pivot table with a source sheet above 31 characters that no sheet of the workbook is named by",
    "T2": "space in the name of a sheet part",
    "A": "ROUND, ROUNDUP, ROUNDDOWN, IFERROR, IFNA, INDEX or NORM.S.DIST with one argument",
}
# how many books have the thing at all: a zero of a rule means little where this is small
OBJECTS = {
    "1": "rules with a format", "2": "names", "3": "own number formats", "4": "numeric cells", "5": "anchors",
    "6": "pivot caches", "7": "controls or sparklines", "11": "headers", "12": "shared strings",
    "14": "FLOOR, CEILING", "15": "$ in formulas", "16": "frozen panes", "17": "data validation", "18": "filter lists",
    "19": "dates in filter lists", "20": "totals rows", "21": "errors in pivot caches", "22": "merged cells",
    "23": "tab color and page setup", "24": "formatted text", "25": "dxf with two children", "27": "groups of shapes",
    "K1": "cells with shared strings", "K2": "tables", "K9": "tables", "K10": "shared formulas",
    "K8": "calculation chains", "P1": "pivot tables with column fields", "P2": "pivot tables with a source sheet",
    "A": "such functions",
}

NUMBER = re.compile(r"\s*[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?\s*")
CELL = re.compile(r"\$?([A-Z]{1,3})\$?(\d{1,7})")
BARE_CELL = re.compile(r"(?<![!:\w$.\]?])\$?([A-Z]{1,3})\$?(\d{1,7})(?![\w(!.\[])")
DOLLAR_WORD = re.compile(r"[\w.$\\?]*\$[\w.$\\?]*")
DOLLAR_REF = re.compile(r"(?i)\$?[A-Z]{1,3}\$?\d{1,7}|\$?[A-Z]{1,3}|\$?\d{1,7}")
ODD = "\ue000"
ODD_WORD = re.compile(rf"[\w.$\\?{ODD}]*{ODD}[\w.$\\?{ODD}]*")
CALL = re.compile(r"(?i)(?<![\w.])(?:FLOOR|CEILING)\(")
NEEDS_TWO = re.compile(r"(?i)(?<![\w.])(?:ROUND|ROUNDUP|ROUNDDOWN|IFERROR|INDEX|_xlfn\.IFNA|_xlfn\.NORM\.S\.DIST)\(")
TABLE_REF = re.compile(r"[^\W\d][\w.]*\[")
R1C1 = re.compile(r"(?i)(?=.)(?:R\d*)?(?:C\d*)?")
ERROR_WORD = re.compile(r"(?:[\w.]+!)?#(?:REF!|DIV/0!|NAME\?|NULL!|NUM!|VALUE!)")
SHEET_REF = re.compile(r"(?i)[\w.]!(?:\$?[A-Z]{1,3}\$?\d{1,7}(?![\w.(\[!])|\$?[A-Z]{1,3}:|\$?\d{1,7}:)")
ESCAPE = re.compile(r"_x[0-9A-Fa-f]{4}_")
ERRORS = {
    "#N/A", "#REF!", "#NAME?", "#DIV/0!", "#NULL!", "#NUM!", "#VALUE!", "#GETTING_DATA", "#SPILL!", "#CALC!", "#FIELD!",
    "#BLOCKED!", "#CONNECT!", "#UNKNOWN!", "#BUSY!", "#EXTERNAL!", "#PYTHON!",
}
SHEET_ORDER = """
sheetPr dimension sheetViews sheetFormatPr cols sheetData sheetCalcPr sheetProtection protectedRanges scenarios
autoFilter sortState dataConsolidate customSheetViews mergeCells phoneticPr conditionalFormatting dataValidations
hyperlinks printOptions pageMargins pageSetup headerFooter rowBreaks colBreaks customProperties cellWatches
ignoredErrors smartTags drawing legacyDrawing legacyDrawingHF drawingHF picture oleObjects controls webPublishItems
tableParts extLst
""".split()
DXF_ORDER = ["font", "numFmt", "fill", "alignment", "border", "protection", "extLst"]


class Skipped(Exception):
    """A part this script does not read: a DTD or too large. Not a fault of the book."""


def space(tag):
    return tag[1:].split("}")[0] if tag[:1] == "{" else ""


def local(tag):
    return tag.rsplit("}", 1)[-1]


def children(element, name):
    return [c for c in element if local(c.tag) == name]


def is_address(name):
    """T1, xfd1048576, T01, and the R1C1 kind: C, RC, R1, R1C1. Excel opens books with XFE1, A1048577 and A0."""
    if R1C1.fullmatch(name or ""):
        parts = re.fullmatch(r"(?i)(?:R(\d*))?(?:C(\d*))?", name)
        return all(not n or 1 <= int(n) <= last for n, last in zip(parts.groups(), (1048576, 16384)))
    place = cell((name or "").upper()) if "$" not in (name or "") else None
    return bool(place) and place[0] <= 16384 and 1 <= place[1] <= 1048576


def flag(element, name, default):
    return (element.get(name) or default) in ("1", "true")


def is_ordered(element, sequence):
    found = [sequence.index(local(c.tag)) for c in element if local(c.tag) in sequence]
    return found == sorted(found)


# Trash items of a package (ECMA-376 Part 2) have no content type by design; Excel opens books with them.
TRASH = re.compile(r"\[trash\]/[0-9a-f]{4}\.dat")


def units(text):
    """Length as Excel counts it: UTF-16 units."""
    return len(text) + sum(ord(c) > 0xFFFF for c in text)


def column(letters):
    number = 0
    for letter in letters:
        number = number * 26 + ord(letter) - 64
    return number


def cell(address):
    match = CELL.fullmatch(address or "")
    return (column(match[1]), int(match[2])) if match else None


def area(ref):
    ends = [cell(p) for p in (ref or "").split(":")]
    return ends[0] + ends[-1] if all(ends) else None


def number_of(text, default=0.0):
    try:
        return float(text)
    except (TypeError, ValueError):
        return default


def bare(formula):
    """The formula without its string constants, and with quoted sheet names as one letter."""
    formula = re.sub(r"'(?:[^']|'')*'", "Q", re.sub(r'"(?:[^"]|"")*"', '""', formula))
    # a mark belongs to its letter; a word with a sign nobody knows in a formula is not judged
    return formula if formula.isascii() else ODD_WORD.sub("1", "".join(map(role, formula)))


def role(character):
    kind = unicodedata.category(character)
    if character.isascii() or kind[0] in "LN" or kind == "Cc" or kind[0] == "Z":
        return character
    return "\u00e9" if kind[0] == "M" else ODD


def without_brackets(formula):
    out, depth, i = [], 0, 0
    while i < len(formula):
        c = formula[i]
        if depth and c == "'":
            i += 1
        elif c == "[":
            depth += 1
        elif c == "]" and depth:
            depth -= 1
        elif not depth:
            out.append(c)
        i += 1
    return "".join(out)


def argument_counts(formula, calls=CALL):
    for call in calls.finditer(formula):
        depth, count = 0, 1
        for c in formula[call.end():]:
            if c in "({[":
                depth += 1
            elif c in ")}]":
                if not depth:
                    break
                depth -= 1
            elif c == "," and not depth:
                count += 1
        yield count


def format_fault(code):
    i, quoted, rest = 0, False, []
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
            rest.append(c)
        i += 1
    if quoted:
        return "3"
    rest = re.sub(r"(?i)general|am/pm|a/p|e[+-]|[ymdhsbgnea]", "", "".join(rest))
    return "3w" if re.search(r"[A-Za-z]", rest) else None


def heading(text):
    """A heading as it is compared: escapes read, spaces and breaks as one space, no case."""
    text = re.sub(r"_x([0-9A-Fa-f]{4})_", lambda m: chr(int(m[1], 16)), text or "")
    return " ".join(text.split()).casefold()


class Book:
    def __init__(self, path):
        self.hits = collections.Counter()
        self.has = set()
        self.zip = zipfile.ZipFile(path)
        self.names = [i.filename for i in self.zip.infolist() if not i.is_dir()]
        self.byKey = {self.key(n): n for n in self.names}
        self.relationships = {}
        self.links = 0
        self.dxfs = None
        self.strings = 0
        self.texts = []
        self.sheet_names = set()
        self.formats = None
        self.chain = {}  # sheetId: cells
        self.numbers = {}  # part: sheetId

    @staticmethod
    def key(name):
        return unquote(name.replace("\\", "/")).lstrip("/").lower()

    # reading

    def open(self, key):
        info = self.zip.getinfo(self.byKey[key])
        if info.file_size > MAX_PART:
            raise Skipped
        with self.zip.open(info) as stream:
            head = stream.read(4096).replace(b"\0", b"")
        if b"<!DOCTYPE" in head:
            raise Skipped
        return self.zip.open(info)

    def tree(self, key):
        if self.zip.getinfo(self.byKey[key]).file_size > MAX_TREE:
            raise Skipped
        with self.open(key) as stream:
            return ET.parse(stream).getroot()

    def part(self, key, watched=True):
        """The root of a part, or nil; broken XML is rule 36 where Excel needs the part."""
        if key is None or key not in self.byKey:
            return None
        try:
            return self.tree(key)
        except Skipped:
            self.hits["skipped"] += 1
        except (ET.ParseError, zipfile.BadZipFile, EOFError, OSError, ValueError, LookupError):
            self.hits["36" if watched else "unread"] += 1
        except Exception:  # zlib.error and whatever a damaged archive gives
            self.hits["36" if watched else "unread"] += 1
        return None

    def targets(self, key, *kinds):
        return [t for kind, t in self.relationships.get(key, {}).values() if kind in kinds and t]

    # the package

    def scan(self):
        types = self.part("[content_types].xml")
        if types is None:
            self.hits["no package"] += 1
            return
        self.scan_types(types)
        for name in self.names:
            if name.lower().endswith(".rels"):
                self.scan_relationships(name)
        main = next(iter(self.targets("", "officeDocument")), None)
        if main and main.endswith(".bin"):
            self.hits["binary workbook"] += 1
            return
        root = self.part(main)
        if root is None or local(root.tag) != "workbook":
            self.hits["no workbook"] += 1
            return
        listed = [e for e in root.iter() if local(e.tag) == "sheet" and space(e.tag) in MAIN]
        self.hits["S1"] += not listed
        self.hits["S2"] += bool(listed) and all(e.get("state") in ("hidden", "veryHidden") for e in listed)
        self.scan_workbook(main, root)
        styles = next(iter(self.targets(main, "styles")), None)
        if (root := self.part(styles)) is not None:
            self.scan_styles(root)
        for key in self.targets(main, "sharedStrings")[:1]:
            if not self.stream(self.scan_strings, key):
                self.strings = float("inf")  # not known, so no number is outside
        for key in self.targets(main, "calcChain")[:1]:
            self.stream(self.scan_chain, key)
        for key in dict.fromkeys(self.targets(main, "worksheet")):
            tables = [t for t in map(self.part, self.targets(key, "table")) if t is not None]
            for table in tables:
                self.scan_filters(table)
            self.stream(self.scan_sheet, key, tables, self.chain.get(self.numbers.get(key), set()))
        every = {pair for d in self.relationships.values() for pair in d.values() if pair[1]}
        for kind, key in sorted(every):
            scan = {"drawing": self.scan_drawing, "pivotCacheDefinition": self.scan_cache, "pivotTable": self.scan_pivot}.get(kind)
            if scan and (root := self.part(key, watched=False)) is not None:
                scan(root)

    def stream(self, scan, key, *more):
        try:
            with self.open(key) as stream:
                events = ET.iterparse(stream, ("start", "end"))
                scan(events, *more)
            return True
        except Skipped:
            self.hits["skipped"] += 1
        except KeyError:
            pass
        except Exception:
            self.hits["36"] += 1
        return False

    def is_cleaned(self, key):
        """What programs leave in a [trash] item: FF FF FF FF, then zeros or nothing. Excel did not open a book with other bytes."""
        info = self.zip.getinfo(self.byKey[key])
        if not 4 <= info.file_size <= MAX_TREE:
            return False
        try:
            data = self.zip.read(info)
        except (zipfile.BadZipFile, EOFError, OSError, ValueError, NotImplementedError, RuntimeError):
            return False
        return data[:4] == b"\xff" * 4 and not any(data[4:])

    def scan_types(self, root):
        defaults = {(e.get("Extension") or "").lower() for e in children(root, "Default")}
        overrides = {self.key(e.get("PartName") or "") for e in children(root, "Override")}
        for key in self.byKey:
            if TRASH.fullmatch(key) and self.is_cleaned(key):
                continue
            if key != "[content_types].xml" and key not in overrides and key.rsplit(".", 1)[-1] not in defaults:
                self.hits["31"] += 1

    def scan_relationships(self, name):
        name = name.replace("\\", "/")
        folder = posixpath.dirname(posixpath.dirname(name)).lstrip("/")
        source = self.key(posixpath.join(folder, posixpath.basename(name)[:-5]))
        root = self.part(self.key(name), watched=False)
        if root is None:
            return
        found = {}
        for element in children(root, "Relationship"):
            kind = (element.get("Type") or "").rsplit("/", 1)[-1]
            target = None
            if (element.get("TargetMode") or "").lower() != "external":
                path = unquote((element.get("Target") or "").split("#")[0]).replace("\\", "/")
                path = path if path.startswith("/") else posixpath.normpath(posixpath.join(folder, path))
                target = path.lstrip("/").lower() if (element.get("Target") or "").split("#")[0] else source
                if target not in self.byKey:
                    self.hits["32"] += 1
                    target = None
            found[element.get("Id")] = (kind, target)
        self.relationships[source] = found

    def scan_workbook(self, main, root):
        relations, seen = self.relationships.get(main, {}), set()
        for sheet in (e for e in root.iter() if local(e.tag) == "sheet" and space(e.tag) in MAIN):
            name = sheet.get("name") or ""
            self.hits["8"] += units(ESCAPE.sub(".", name)) > 31
            self.sheet_names.add(name.lower())
            self.hits["34"] += name.lower() in seen
            seen.add(name.lower())
            identifier = next((v for k, v in sheet.attrib.items() if space(k) in RELS and local(k) == "id"), "")
            if not identifier:
                self.hits["33w"] += 1
            elif not relations.get(identifier, (None, None))[1]:
                self.hits["33"] += 1
            else:
                part = relations[identifier][1]
                self.numbers[part] = sheet.get("sheetId")
                self.hits["T2"] += " " in self.byKey[part] and relations[identifier][0] == "worksheet"
        self.links = sum(local(e.tag) == "externalReference" for e in root.iter())
        for name in (e for e in root.iter() if local(e.tag) == "definedName" and space(e.tag) in MAIN):
            self.has.add("2")
            text = "".join(name.itertext())
            if not text:
                self.hits["2"] += 1
                continue
            plain = bare(text)
            places = [(column(m[1]), int(m[2])) for m in BARE_CELL.finditer(without_brackets(plain))]
            self.hits["13"] += any(c <= 16384 and 0 < r <= 1048576 for c, r in places)
            self.hits["28"] += "$#REF!." in text
            self.hits["30"] += ";" in without_brackets(re.sub(r"\{[^}]*\}", "", plain))
            self.hits["37"] += any(int(n) > self.links for n in re.findall(r"\[(\d{1,9})\]", text))
            self.scan_formula(text)

    def scan_styles(self, root):
        groups = {local(e.tag): e for e in root}
        self.dxfs = len(children(groups["dxfs"], "dxf")) if "dxfs" in groups else 0
        for dxf in groups.get("dxfs", ()):
            if len(dxf) > 1:
                self.has.add("25")
            self.hits["25"] += not is_ordered(dxf, DXF_ORDER)
        for font in groups.get("fonts", ()):
            self.hits["9"] += any(units(ESCAPE.sub(".", e.get("val") or "")) > 31 for e in children(font, "name"))
            self.hits["10"] += any(not 1 <= number_of(e.get("val"), -1) <= 409.55 for e in children(font, "sz"))
        sizes = [len(groups.get(name, ())) for name in ("fonts", "fills", "borders")]
        self.formats = len(groups.get("cellXfs", ())) or None
        for form in [*groups.get("cellXfs", ()), *groups.get("cellStyleXfs", ())]:
            used = [number_of(form.get(name)) for name in ("fontId", "fillId", "borderId")]
            self.hits["K4"] += any(u >= s for u, s in zip(used, sizes))
        for element in groups.get("numFmts", ()):
            self.has.add("3")
            if fault := format_fault(element.get("formatCode") or ""):
                self.hits[fault] += 1

    def scan_chain(self, events):
        _, root = next(events)
        sheet = None
        for event, element in events:
            if event == "end" and local(element.tag) == "c":
                self.has.add("K8")
                sheet = element.get("i") or sheet
                if place := cell(element.get("r")):
                    self.chain.setdefault(sheet, set()).add(place)
                root.clear()

    def scan_strings(self, events):
        _, root = next(events)
        for event, element in events:
            if event != "end" or local(element.tag) != "si":
                continue
            self.has.add("12")
            self.strings += 1
            runs = children(element, "r")
            texts = ["".join(t.text or "" for t in children(run, "t")) for run in runs]
            if runs:
                self.has.add("24")
                self.hits["24"] += sum(not t for t in texts[:-1])
                self.hits["24w"] += not texts[-1]
            whole = "".join([t.text or "" for t in children(element, "t")] + texts)
            self.texts.append(whole if len(whole) < 4096 else "\0")
            self.hits["12"] += units(ESCAPE.sub(".", whole)) > 32768 if len(whole) > 16384 else 0
            root.clear()

    def scan_drawing(self, root):
        for anchor in (e for e in root if local(e.tag).endswith("Anchor")):
            self.has.add("5")
            self.hits["5"] += all(local(e.tag) in ("from", "to", "ext", "pos", "clientData") for e in anchor)
            for group in (e for e in anchor.iter() if local(e.tag) == "grpSp" and space(e.tag) in XDR):
                self.has.add("27")
                inner = list(group) + [c for e in children(group, "nvGrpSpPr") for c in e]
                self.hits["27"] += any(
                    space(e.tag) in DRAWING and local(e.tag) in ("grpSpPr", "nvGrpSpPr", "cNvGrpSpPr", "cNvPr")
                    for e in inner)

    def scan_pivot(self, root):
        if any(children(e, "field") for e in children(root, "colFields")):
            self.has.add("P1")
            self.hits["P1"] += any(number_of(e.get("firstHeaderRow"), 0) >= 2 for e in children(root, "location"))

    def scan_cache(self, root):
        for source in (e for s in children(root, "cacheSource") for e in children(s, "worksheetSource")):
            name = source.get("sheet") or ""
            if name and not any(space(k) in RELS and local(k) == "id" and v for k, v in source.attrib.items()):
                self.has.add("P2")
                self.hits["P2"] += units(ESCAPE.sub(".", name)) > 31 and name.lower() not in self.sheet_names
        for items in (e for e in root.iter() if local(e.tag) == "sharedItems"):
            if (flag(items, "containsDate", "0")
                    and (items.get("minValue") or items.get("maxValue"))):
                self.has.add("6")
                self.hits["6"] += 1  # dates and numbers: Excel itself writes only the dates, list or no list
                continue
            if not len(items):
                continue  # Excel opens a book with wrong flags of a field that lists no values
            self.has.add("6")
            strings, numbers = flag(items, "containsString", "1"), flag(items, "containsNumber", "0")
            wrong = not flag(items, "containsSemiMixedTypes", "1") and (strings or flag(items, "containsBlank", "0"))
            if flag(items, "containsMixedTypes", "0") and not strings:
                if flag(items, "containsDate", "0"):
                    self.hits["6w"] += 1
                else:
                    wrong = True
            values = [e.get("v") or "" for e in children(items, "n")]
            if numbers and values and not flag(items, "containsInteger", "0"):
                wrong = wrong or all(number_of(v, 0.5).is_integer() for v in values)
            self.hits["6"] += wrong
            for error in children(items, "e"):
                self.has.add("21")
                self.hits["21"] += error.get("v") not in ERRORS

    # sheets

    def scan_formula(self, text):
        if "$" in text:
            self.has.add("15")
            words = DOLLAR_WORD.findall(without_brackets(bare(text)))
            self.hits["15"] += any(not DOLLAR_REF.fullmatch(w) for w in words)
        if "FLOOR(" in text or "CEILING(" in text:
            counts = list(argument_counts(bare(text)))
            if counts:
                self.has.add("14")
            self.hits["14"] += any(c != 2 for c in counts)
        if NEEDS_TWO.search(text):
            self.has.add("A")
            self.hits["A"] += any(c < 2 for c in argument_counts(bare(text), NEEDS_TWO))

    def scan_filters(self, root):
        for filters in (e for e in root.iter() if local(e.tag) == "filters"):
            self.has.add("18")
            if children(filters, "dateGroupItem"):
                self.has.add("19")
            self.hits["18"] += any(not e.get("val") for e in children(filters, "filter"))
            self.hits["19"] += not is_ordered(filters, ["filter", "dateGroupItem"])

    def scan_sheet(self, events, tables, chain):
        chain = set(chain)
        totals = {}  # row: {column: tableColumn}
        headings = {}  # row: {column: [name, what the cell has: None nothing, "" text of the name, a rule]}
        for table in tables:
            place = area(table.get("ref"))
            if place and number_of(table.get("headerRowCount"), 1) > 0:
                self.has.add("K2")
                names = [e.get("name") for e in table.iter() if local(e.tag) == "tableColumn"]
                headings.setdefault(place[1], {}).update(
                    {c: [heading(n), "K2"] for c, n in zip(range(place[0], place[2] + 1), names)})
            if place and number_of(table.get("totalsRowCount")) > 0:
                self.has.add("20")
                columns = [e for e in table.iter() if local(e.tag) == "tableColumn"]
                totals.setdefault(place[3], {}).update({place[0] + i: c for i, c in enumerate(columns)})
        _, root = next(events)
        if local(root.tag) != "worksheet":
            return
        depth, data, last_row, sections = 0, None, 0, []
        for event, element in events:
            name = local(element.tag)
            if event == "start":
                depth += 1
                if depth == 1 and name in SHEET_ORDER:
                    sections.append(SHEET_ORDER.index(name))
                if depth == 1 and name == "sheetData":
                    data = element
                continue
            depth -= 1
            if depth == 1 and data is not None and name == "row":
                last_row = self.scan_row(element, last_row, totals, headings, chain)
                data.clear()
            elif depth == 0:
                data = None
                self.scan_section(element, name)
                root.clear()
        if SHEET_ORDER.index("tableParts") in sections:
            # Excel does not look at a table that the sheet itself does not name
            self.has.add("K9")
            for _, rule in (pair for row in headings.values() for pair in row.values()):
                self.hits[rule] += rule != ""
            self.hits["K9"] += sum(is_address(table.get("displayName")) for table in tables)
        self.hits["K8"] += len(chain)
        self.hits["K3"] += sections != sorted(sections)

    def scan_row(self, row, last_row, totals, headings, chain):
        number = int(number_of(row.get("r"), last_row + 1))
        self.hits["35"] += number <= last_row
        last, wanted, waiting = 0, totals.get(number), headings.get(number)
        for element in row:
            if local(element.tag) != "c":
                continue
            address = element.get("r")
            place = cell(address) if address else (last + 1, number)
            if not place:
                continue  # Excel opens a book with such an address (bad-13)
            self.hits["35"] += place[0] <= last
            last = place[0]
            if self.formats:
                self.hits["K5"] += number_of(element.get("s")) >= self.formats
            if waiting and last in waiting:
                waiting[last][1] = self.judge_heading(element, waiting[last][0])
            if not len(element):
                continue
            value = formula = None
            for child in element:
                if local(child.tag) == "v":
                    value = child.text
                elif local(child.tag) == "f":
                    formula = child.text or ""
                    chain.discard((last, number))
                    if child.get("t") in ("array", "dataTable") and (whole := area(child.get("ref"))) and chain:
                        chain -= {(c, r) for c, r in chain if whole[0] <= c <= whole[2] and whole[1] <= r <= whole[3]}
                    if child.get("t") == "shared" and child.get("ref"):
                        self.has.add("K10")
                        self.hits["K10"] += bool(SHEET_REF.search(ERROR_WORD.sub("", bare(formula))))
                    self.scan_formula(formula)
                elif local(child.tag) == "is":
                    self.has.add("12")
                    whole = "".join(t.text or "" for t in inline_texts(child))
                    self.hits["12"] += units(ESCAPE.sub(".", whole)) > 32767 if len(whole) > 16384 else 0
            if element.get("t") == "s" and value:
                self.has.add("K1")
                self.hits["K1"] += number_of(value, -1) >= self.strings
            if (element.get("t") or "n") == "n" and value:
                self.has.add("4")
                self.hits["4"] += not NUMBER.fullmatch(value)
            if wanted and (table := wanted.get(last)) is not None:
                self.hits["20"] += formula is not None and not table.get("totalsRowFunction")
                self.hits["20w"] += formula is None and bool(value) and not table.get("totalsRowLabel")
        return max(number, last_row)

    def judge_heading(self, element, name):
        """What a heading cell has against the name of its column; "": nothing."""
        kind, value = element.get("t") or "n", "".join(c.text or "" for c in children(element, "v"))
        if kind == "inlineStr":
            value = "".join(t.text or "" for i in children(element, "is") for t in inline_texts(i))
        elif kind == "s" and value:
            number = int(number_of(value, -1))
            if not 0 <= number < len(self.texts):
                return ""  # K1
            value = self.texts[number]
        if not heading(value):
            return "K2"
        if heading(value) == name:
            return "K2t" if kind == "n" else ""
        return "K2t" if kind in ("n", "s", "str", "inlineStr") else ""

    def scan_section(self, element, name):
        if name == "sheetPr":
            if children(element, "tabColor") and children(element, "pageSetUpPr"):
                self.has.add("23")
            self.hits["23"] += not is_ordered(element, ["tabColor", "outlinePr", "pageSetUpPr"])
        elif name == "sheetViews":
            for pane in (e for e in element.iter() if local(e.tag) == "pane"):
                if (pane.get("state") or "").startswith("frozen"):
                    self.has.add("16")
                    first = cell(pane.get("topLeftCell"))
                    split = number_of(pane.get("xSplit")), number_of(pane.get("ySplit"))
                    self.hits["16"] += bool(first) and (first[0] <= split[0] or first[1] <= split[1])
        elif name == "headerFooter":
            if len(element):
                self.has.add("11")
            self.hits["11"] += any(units(ESCAPE.sub(".", e.text or "")) > 255 for e in element)
        elif name == "mergeCells":
            self.has.add("22")
            self.hits["22"] += overlaps([a for a in (area(e.get("ref")) for e in element) if a])
        elif name == "conditionalFormatting":
            rules = children(element, "cfRule")
            self.hits["26"] += not rules
            for rule in rules:
                if rule.get("dxfId") is not None and self.dxfs is not None:
                    self.has.add("1")
                    self.hits["1"] += (rule.get("type") not in ("colorScale", "dataBar", "iconSet")
                                       and number_of(rule.get("dxfId"), -1) >= self.dxfs)
                for formula in children(rule, "formula"):
                    self.scan_formula(formula.text or "")
        elif name == "dataValidations":
            for formula in (e for e in element.iter() if local(e.tag) in ("formula1", "formula2")):
                self.has.add("17")
                plain = bare(formula.text or "")
                self.hits["17"] += bool(TABLE_REF.search(plain))
                self.hits["29"] += "#REF!!" in plain
                self.scan_formula(formula.text or "")
        elif name == "autoFilter":
            self.scan_filters(element)
        for list_ in (e for e in element.iter() if local(e.tag) in ("controls", "sparklineGroups")):
            self.has.add("7")
            self.hits["7"] += not len(list_)


def inline_texts(item):
    """The visible texts of a cell that holds its own string: phonetic runs are left out."""
    return [t for part in [item, *children(item, "r")] for t in children(part, "t")]


def overlaps(areas):
    """How many ranges meet an earlier one: a sweep over rows, the columns of the open ranges kept sorted."""
    count, opened, starts = 0, [], []  # opened: (first column, last column, last row), no two of them meet
    for left, top, right, bottom in sorted(areas, key=lambda a: (a[1], a[0])):
        at = bisect.bisect_left(starts, left)
        while at > 0 and opened[at - 1][2] < top:
            at -= 1
            del opened[at], starts[at]
        while at < len(opened) and opened[at][0] <= right and opened[at][2] < top:
            del opened[at], starts[at]
        before = at > 0 and opened[at - 1][1] >= left
        after = at < len(opened) and opened[at][0] <= right
        if before or after:
            count += 1
            continue
        opened.insert(at, (left, right, bottom))
        starts.insert(at, left)
    return count


def scan(path):
    warnings.simplefilter("ignore")  # zipfile names parts in them
    started = time.time()
    try:
        book = Book(path)
    except Exception:
        return {"not a zip": 1}, [], 0.0
    try:
        book.scan()
    except Exception:
        book.hits["script failed"] += 1
    return {k: v for k, v in book.hits.items() if v}, sorted(book.has), time.time() - started


def books(places):
    for place in map(pathlib.Path, places):
        if place.is_dir():
            yield from sorted(p for p in place.rglob("*") if p.suffix.lower() in SUFFIXES and p.name[:2] != "~$")
        else:
            yield place


def results(places, jobs):
    paths = list(dict.fromkeys(books(places)))
    with ProcessPoolExecutor(jobs) as pool:
        yield from zip(paths, pool.map(scan, map(str, paths)))


def measure(places, jobs):
    found, total, objects = collections.Counter(), collections.Counter(), collections.Counter()
    read, longest = 0, 0.0
    for _, (hits, has, seconds) in results(places, jobs):
        read, longest = read + 1, max(longest, seconds)
        found.update(hits.keys())
        total.update(hits)
        objects.update(has)
    print(f"books: {read}; longest: {longest:.0f} s")
    print(f"{'rule':5}{'books':>6}{'places':>9}{'have it':>9}  what")
    for rule, text in RULES.items():
        have = objects[rule] if rule in OBJECTS else ""
        note = f" [{OBJECTS[rule]}]" if rule in OBJECTS else ""
        print(f"{rule:5}{found[rule]:>6}{total[rule]:>9}{have:>9}  {text}{note}")
    for key in sorted(set(found) - set(RULES)):
        print(f"{key}: {found[key]} books")


def main(arguments):
    jobs = 3
    if "--jobs" in arguments:
        at = arguments.index("--jobs")
        jobs = int(arguments[at + 1])
        del arguments[at:at + 2]
    if len(arguments) < 2 or arguments[0] not in ("measure", "books"):
        sys.exit(__doc__)
    if arguments[0] == "measure":
        return measure(arguments[1:], jobs)
    for path, (hits, _, _) in results(arguments[1:], jobs):
        print("\t".join([path.name, " ".join(f"{k}:{v}" for k, v in hits.items())]))


if __name__ == "__main__":
    main(sys.argv[1:])
