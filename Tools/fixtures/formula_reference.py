#!/usr/bin/env python3
"""Reference and corpus measurement for techcards A-08 and GSHEET-001 (release 0.5). Dev tool only, read-only.

  python3 -I Tools/fixtures/formula_reference.py report <book>                          # sheet names, addresses: do not publish
  python3 -I Tools/fixtures/formula_reference.py measure <manifest or folder> <out.jsonl> [workers]    # counters only, resumable
  python3 -I Tools/fixtures/formula_reference.py summary <out.jsonl>...
"""
import collections
import json
import multiprocessing
import os
import re
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.dirname(HERE))
import name001_measure as N  # noqa: E402
import pkg_reference as P  # noqa: E402
import range001_measure as R  # noqa: E402

ERRORS = {"#NULL!", "#DIV/0!", "#VALUE!", "#REF!", "#NAME?", "#NUM!", "#N/A", "#GETTING_DATA"}
# with _xlfn. in a file ([MS-XLSX] 2.2.2, Functions); the list is by memory, see the card
# [MS-XLSX] 2.2.3, all that have _xlfn. there, and the newer ones by the list of functions of Microsoft Support
FUTURE = set("""ACOT ACOTH AGGREGATE ARABIC BASE BETA.DIST BETA.INV BINOM.DIST BINOM.DIST.RANGE BINOM.INV BITAND BITLSHIFT BITOR
BITRSHIFT BITXOR BYCOL BYROW CEILING.MATH CEILING.PRECISE CHISQ.DIST CHISQ.DIST.RT CHISQ.INV CHISQ.INV.RT CHISQ.TEST
CHOOSECOLS CHOOSEROWS COMBINA CONCAT CONFIDENCE.NORM CONFIDENCE.T COT COTH COVARIANCE.P COVARIANCE.S CSC CSCH DAYS
DECIMAL DROP ERF.PRECISE ERFC.PRECISE EXPAND EXPON.DIST F.DIST F.DIST.RT F.INV F.INV.RT F.TEST FIELDVALUE FILTER
FILTERXML FLOOR.MATH FLOOR.PRECISE FORECAST.ETS FORECAST.ETS.CONFINT FORECAST.ETS.SEASONALITY FORECAST.ETS.STAT
FORECAST.LINEAR FORMULATEXT GAMMA GAMMA.DIST GAMMA.INV GAMMALN.PRECISE GAUSS HSTACK HYPGEOM.DIST IFNA IFS IMCOSH IMCOT
IMCSC IMCSCH IMSEC IMSECH IMSINH IMTAN ISFORMULA ISOMITTED ISOWEEKNUM LAMBDA LET LOGNORM.DIST LOGNORM.INV MAKEARRAY MAP
MAXIFS MINIFS MODE.MULT MODE.SNGL MUNIT NEGBINOM.DIST NORM.DIST NORM.INV NORM.S.DIST NORM.S.INV NUMBERVALUE PDURATION
PERCENTILE.EXC PERCENTILE.INC PERCENTRANK.EXC PERCENTRANK.INC PERMUTATIONA PHI POISSON.DIST PQSOURCE PY PYTHON_STR
PYTHON_TYPE PYTHON_TYPENAME QUARTILE.EXC QUARTILE.INC QUERYSTRING RANDARRAY RANK.AVG RANK.EQ REDUCE RRI SCAN SEC SECH
SEQUENCE SHEET SHEETS SKEW.P SORT SORTBY STDEV.P STDEV.S SWITCH T.DIST T.DIST.2T T.DIST.RT T.INV T.INV.2T T.TEST TAKE
TEXTAFTER TEXTBEFORE TEXTJOIN TEXTSPLIT TOCOL TOROW UNICHAR UNICODE UNIQUE VAR.P VAR.S VSTACK WEBSERVICE WEIBULL.DIST
WRAPCOLS WRAPROWS XLOOKUP XOR Z.TEST""".split())
FUTURE |= set("""ANCHORARRAY ARRAYTOTEXT DETECTLANGUAGE ENCODEURL GROUPBY IMAGE PERCENTOF PIVOTBY REGEXEXTRACT REGEXREPLACE REGEXTEST
TRANSLATE TRIMRANGE VALUETOTEXT XMATCH""".split())
GOOGLE_ONLY = set("""ARRAYFORMULA ARRAY_CONSTRAIN COUNTUNIQUE COUNTUNIQUEIFS FLATTEN GOOGLEFINANCE GOOGLETRANSLATE
IMPORTDATA IMPORTFEED IMPORTHTML IMPORTRANGE IMPORTXML ISEMAIL ISURL ISDATE JOIN QUERY REGEXMATCH SORTN SPARKLINE SPLIT""".split())
WONT_OPEN = {"xlwsNoPrefix", "parameterName", "parameterNoPrefix", "rangeInBraces"}
VOLATILE = {"NOW", "TODAY", "RAND", "RANDBETWEEN", "OFFSET", "INDIRECT", "CELL", "INFO", "RANDARRAY"}
DUMMY = "__XLUDF.DUMMYFUNCTION"
FIRST = 5

STRING = re.compile(r'"(?:[^"]|"")*"')
QUOTED = re.compile(r"'(?:[^']|'')*'(?=!)")
ESCAPED = re.compile(r"'[#\[\]'@]")                                       # in the heading of a column
CALL = re.compile(r"(?<![\w.])((?:_xl\w*\.)*)([A-Za-z_][\w.]*)\(")
LOST_COLUMN = re.compile(r"\[#REF!\](?![\w.: ]*!|')", re.I)                 # Table1[#REF!]; with a sheet after it, a lost book
PATH = re.compile(r"\[[^\[\]]*\.xl\w+\]", re.I)
WHOLE = re.compile(r"(?<![\w.$:])(?:\$?[A-Z]{1,3}:\$?[A-Z]{1,3}|\$?\d+:\$?\d+)(?![\w.(:])", re.I)
CELLS = re.compile(r"(?<![\w.$\\?])\$?[A-Z]{1,3}\$?\d{1,7}(?![\w.(\\?])", re.I)
ROW_COLUMN = re.compile(r"(?:[rc]|rc|r\d+c\d*)$", re.I)                    # an R1C1 address that is no A1 address; r5, c5, rc5 are both
BRACES = re.compile(r"\{([^{}]*)\}")
PLAIN = re.compile(r'""|#[A-Z/0-9]+[!?]?|[-+]?[\d.]+(?:E[-+]?\d+)?|TRUE|FALSE|[\s,;]', re.I)
CELL_F = (rb"<%sc\b([^>]*)>\s*<%sf\b((?:[^>\"']|\"[^\"]*\"|'[^']*')*?)(?:/>|>([^<]*)</%sf\s*>)"
          rb"\s*(?:<%sv\b[^>]*?(?:/>|>([^<]*)</))?")
CELL_E = rb"<%sc\b([^>]*\bt=[\"']e[\"'][^>]*)>\s*<%sv\b[^>]*>([^<]*)<"
CELL_S = rb"<%sc\b([^>]*\bt=[\"']s[\"'][^>]*)>\s*<%sv\b[^>]*>(%s)<"
TAG = re.compile(rb"<(?:[\w.\-]+:)?(cfRule|dataValidation|sparkline|conditionalFormatting|dataValidations|sparklineGroups|f|formula|formula1"
                 rb"|formula2|calculatedColumnFormula|totalsRowFormula|Fmla\w+)\b[^>]*>([^<]*)")
F_ATTR = re.compile(rb"\s(textlink|linkedCell|listFillRange|fmla\w+|formula|macro)\s*=\s*(?:\"([^\"]*)\"|'([^']*)')", re.I)
REF_ATTR = re.compile(rb"<(?:[\w.\-]+:)?(\w+)\b[^>]*?\s([\w:]+)\s*=\s*\"[^\"]*#REF![^\"]*\"")
MAC = (b"urn:schemas-microsoft-com:mac:vml", b"http://schemas.microsoft.com/office/mac/excel/2008/main")


def bare(text):
    """The formula without the letters of its constants, sheet names and escaped headings."""
    return ESCAPED.sub("_", QUOTED.sub("_", STRING.sub('""', text)))


def without_look_alikes(text):
    """$E:$E and $E$9 are addresses and MATCH( is a function, whatever the names E and MATCH mean."""
    return CALL.sub("0(", CELLS.sub("0", WHOLE.sub("0", text)))


def arguments(text, name, prefix="*"):
    """The arguments of every call of `name`, as they are written. prefix: "*" with or without _xlfn., "+" with, "{0}" without."""
    for m in re.finditer(rf"(?<![\w.])(?:_xl\w*\.){prefix}{name}\(", text, re.I):
        out, i, start, depth = [], m.end(), m.end(), 0
        while i < len(text):
            c = text[i]
            if c == '"':
                i = STRING.match(text, i).end() if STRING.match(text, i) else len(text)
                continue
            if c in "({[":
                depth += 1
            elif c in ")}]":
                if not depth:
                    yield out + [text[start:i].strip()]
                    break
                depth -= 1
            elif c == "," and not depth:
                out.append(text[start:i].strip())
                start = i + 1
            i += 1


def parameters(text, prefix):
    """The names of the parameters of LAMBDA and LET."""
    for args in arguments(text, "LAMBDA", prefix):
        yield from (a.strip("[] ") for a in args[:-1])
    for args in arguments(text, "LET", prefix):
        yield from args[:-1:2]


def format_kind(literal):
    """What a Russian Excel makes of a format written for an English one (checked with Russian settings only)."""
    s = literal[1:-1].replace('""', '"')
    s = re.sub(r"\\.|\"[^\"]*\"|\[[^\]]*\]", "", s)
    if re.search(r"general", s, re.I):
        return "textError"
    if re.search(r"[ymdhs]", s, re.I):
        return "textLetters"                                              # the code itself instead of a date
    if re.search(r"[гмдчс]", s, re.I):
        return "textRussian"                                              # measured only: right in a Russian Excel
    return "textError" if "." in s else "textSilent" if "," in s else None


def beyond(text, plain):
    """More than Excel allows: 8,192 characters without the prefixes of the file, a function inside more than 64 others."""
    if len(re.sub(r"_xl[a-z]{0,4}\.", "", text, flags=re.I).encode("utf-16-le")) > 2 * 8192:
        return True
    if plain.count("(") < 66:
        return False
    stack, deep = [], 0
    for m in re.finditer(r"([\w.\\?]?)\(|\)", QUOTED.sub("''", plain)):
        if m[0] == ")":
            deep -= stack.pop() if stack else 0
            continue
        stack.append(1 if m[1] else 0)
        deep += stack[-1]
        if deep > 65:
            return True
    return False


SIGNS = re.compile(r"#REF!|_xludf\.|\[\d|\[[^\]]*\.xl", re.I)                # without one of them only a name can tell something


def google_kinds(text, plain, calls):
    """What Excel does not understand in a formula that Google Sheets wrote."""
    out, full = set(), {n.upper() for p, n in calls if not p}
    if DUMMY in plain.upper():
        return {"frozenRest" if "COMPUTED_VALUE" in text else "frozen"}
    out |= {"googleOnly"} if full & GOOGLE_ONLY else set()
    if full & {"SORT", "FILTER"}:                                          # the two that need _xlfn._xlws.
        out.add("xlwsNoPrefix")
    if any(ROW_COLUMN.match(a) for a in parameters(text, "{0}")):
        out.add("parameterName")                                          # the form of Google: no prefix anywhere
    if any(not a.lower().startswith("_xl") for a in parameters(text, "+")):
        out.add("parameterNoPrefix")                                      # _xlfn.LAMBDA(a,…): half of the prefixes
    if any(PLAIN.sub("", b) for b in BRACES.findall(plain)):
        out.add("rangeInBraces")
    if full & FUTURE and not out & WONT_OPEN:
        out.add("noPrefix")
    for args in arguments(text, "TEXT"):
        if len(args) == 2 and STRING.fullmatch(args[1]) and format_kind(args[1]):
            out.add(format_kind(args[1]))
    return out


class Names:
    """Broken names and names that lead to another book, through chains, by the scope Excel uses."""

    def __init__(self, pkg):
        self.names, self.order, self.titles, self.rids, *_ = N.workbook(pkg)
        self.table, users, plain = {}, collections.defaultdict(list), {}
        for n in self.names:
            self.table.setdefault((n.scope, N.fold(n.name)), n)
            plain[id(n)] = u = N.Uses()
            u.add(without_look_alikes(n.body))
            for w in u.words | {q[1] for q in u.qual}:
                users[w].append(n)
        self.marks = {}
        for mark, seeds in (("brokenName", [n for n in self.names if "#REF!" in bare(n.body)]),
                            ("linkName", [n for n in self.names if n.uses.links])):
            found, queue = {id(n) for n in seeds}, list(seeds)
            while queue:
                n = queue.pop()
                for u in users.get(N.fold(n.name), ()):
                    if id(u) not in found and self.resolve(N.fold(n.name), u.scope, plain[id(u)].qual, plain[id(u)].words) is n:
                        found.add(id(u))
                        queue.append(u)
            self.marks[mark] = found
        both = self.marks["brokenName"] | self.marks["linkName"]
        self.words = {N.fold(n.name) for n in self.names if id(n) in both}

    def resolve(self, word, sheet, qual, words):
        for title, w in qual:
            if w == word and title:
                sheet = self.titles.index(title) if title in self.titles else None
            elif w == word and title == "":
                sheet = None
        return self.table.get((sheet, word)) or self.table.get((None, word))

    def kinds(self, text, sheet):
        if not self.words:
            return set()
        text = without_look_alikes(text)
        hit = self.words & {N.fold(w) for w in N.WORDS.findall(bare(text))}
        if not hit:
            return set()
        u, out = N.Uses(), set()
        u.add(text)
        for w in hit & (u.words | {q[1] for q in u.qual}):
            n = self.resolve(w, sheet, u.qual, u.words)
            out |= {m for m, ids in self.marks.items() if n is not None and id(n) in ids}
        return out


class Book:
    def __init__(self, path):
        self.pkg = pkg = P.Package(path)
        main = pkg.parts_ci[pkg.main.lower()]
        self.names = Names(pkg)
        root = re.search(rb"<(?:\w+:)?workbook\b[^>]*>", pkg.read(main))
        app = any(r[1] == "" and r[3].endswith("/extended-properties") for r in pkg.rels)
        self.exported = bool(root) and all(x in root[0] for x in MAC) and not app
        ids = {r[2]: r for r in pkg.rels if r[1].lower() == main.lower()}
        self.sheets = [(i, ids[x][4]) for i, x in enumerate(self.names.rids) if x in ids and ids[x][3] in R.RT_SHEET
                       and (ids[x][4] or "").lower() in pkg.parts_ci]
        self.live = {i for i, x in enumerate(self.names.order, 1)
                     if x in ids and (ids[x][4] or "").lower() in pkg.parts_ci}
        self.cells = collections.defaultdict(dict)       # kind -> {sheet: [count, first addresses]}
        self.places = collections.Counter()              # (place, kind)
        self.saved, self.constants = collections.Counter(), collections.Counter()
        self.reason, self.links, self.functions = collections.Counter(), collections.Counter(), collections.Counter()
        self.speed, self.attrs, self.other = collections.Counter(), collections.Counter(), collections.Counter()
        self.formulas = 0
        self.lost_names()
        self.texts = self.error_texts()
        for i, part in self.sheets:
            self.sheet(i, pkg.parts_ci[part.lower()])
        done = {p.lower() for _, p in self.sheets}
        for part in sorted(pkg.parts):
            if part.lower() not in done and part != main and N.how_to_read(pkg, part) in ("office", "vml"):
                self.outside(part, b"".join(R.entry_chunks(pkg, part)), None)

    def lost_names(self):
        """Names that keep Excel from opening the book, used or not: a link that is not there, a lost column of a table."""
        for n in self.names.names:
            for kind, found in (("lostLink", any(x not in self.live for x in n.uses.links)),
                                ("lostColumn", LOST_COLUMN.search(bare(n.body)))):
                if found:
                    self.places["name", kind] += 1

    def error_texts(self):
        """Indexes of the shared strings that are nothing but the text of an error."""
        part = next((r[4] for r in self.pkg.rels if r[3] in N.RT_STRINGS), None)
        if not part or part.lower() not in self.pkg.parts_ci:
            return []
        items = re.split(rb"<(?:\w+:)?si\b", b"".join(R.entry_chunks(self.pkg, self.pkg.parts_ci[part.lower()])))[1:]
        return [i for i, x in enumerate(items) if b"#" in x
                and b"".join(re.findall(rb"<(?:\w+:)?t\b[^>]*>([^<]*)", x)).decode("utf-8", "replace").strip() in ERRORS]

    def classify(self, text, sheet):
        plain = bare(text)
        if beyond(text, plain):
            return {"unchecked"} if self.exported or SIGNS.search(text) or self.names.kinds(text, sheet) else set()
        rest = LOST_COLUMN.sub("", plain)
        out = {"lostColumn"} if rest != plain else set()
        out |= {"brokenRef"} if "#REF!" in rest.upper() else set()
        if "[" in text:
            u = N.Uses()
            u.add(text)
            for n in u.links:
                out.add(("link", n))
                if n not in self.live:
                    out.add("lostLink")
            if PATH.search(plain) or any(PATH.search(q) for q in QUOTED.findall(STRING.sub('""', text))):
                out.add("linkByPath")
            if u.links:
                out.add("link")
        out |= self.names.kinds(text, sheet)
        calls = CALL.findall(plain)
        out |= {("gs", k) for k in google_kinds(text, plain, calls)}
        out |= {"unknownSaved"} if any(p.lower().endswith("_xludf.") for p, _ in calls) else set()   # Excel's own mark, any origin
        names = {n.upper() for _, n in calls}
        out |= {("speed", f) for f in names & VOLATILE}
        if WHOLE.search(plain):
            out.add(("speed", "wholeColumn"))
            out |= {("speed", "wholeColumnArray")} if "SUMPRODUCT" in names else set()
        if DUMMY in plain.upper() and "COMPUTED_VALUE" not in text:
            source = next((a[0] for a in arguments(text, DUMMY.replace(".", r"\."))), '""')
            inner = {n.upper() for _, n in CALL.findall(bare(source[1:-1].replace('""', '"')))}
            out |= {("fn", f) for f in inner & (GOOGLE_ONLY | FUTURE)} or {("fn", "other")}
            out |= {("other", "longConstant")} if len(source) > 257 else set()
        out |= {("fn", f) for p, f in ((p, n.upper()) for p, n in calls) if not p and f in FUTURE and DUMMY not in plain.upper()}
        return out

    def hit(self, kind, sheet, ref):
        c = self.cells[kind].setdefault(sheet, [0, []])
        c[0] += 1
        if len(c[1]) < FIRST:
            c[1].append(ref)

    def sheet(self, i, part):
        head, buf, patterns, shared, cache = b"", b"", None, {}, {}
        for chunk in R.entry_chunks(self.pkg, part):
            if not head and chunk[:2] in (b"\xff\xfe", b"\xfe\xff"):
                chunk = b"".join(R.entry_chunks(self.pkg, part)).decode("utf-16").encode()
                self.outer = b""
                self.run(i, chunk, self.patterns(chunk), shared, cache)
                break
            if not patterns:
                patterns, head, self.outer = self.patterns(chunk), chunk[:1], b""
            buf += chunk
            cut = buf.rfind(b"<" + patterns[0] + b"c ")
            if cut > 0:
                self.run(i, buf[:cut], patterns, shared, cache)
                buf = buf[cut:]
        else:
            self.run(i, buf, patterns, shared, cache)
        self.outside(part, self.outer, i)

    def patterns(self, chunk):
        m = re.search(rb"<([\w.\-]+:)?worksheet\b", chunk)
        p = m[1] or b"" if m else b""
        texts = b"|".join(b"%d" % x for x in self.texts)
        return p, re.compile(CELL_F % (p, p, p, p)), re.compile(CELL_E % (p, p)), texts and re.compile(CELL_S % (p, p, texts))

    def run(self, i, b, patterns, shared, cache):
        p, cell_f, cell_e, cell_s = patterns
        first, last = b.find(b"<" + p + b"c "), b.rfind(b"</" + p + b"sheetData>")
        if first < 0 and last < 0:
            self.outer += b if len(b) < 1 << 26 else b""
        elif not self.outer:
            self.outer = b[:max(first, 0)] or b" "
        if last >= 0:
            self.outer += b[last:]
        for m in cell_e.finditer(b):
            a = R.attrs_of(m[1])
            self.constants[N.unescape(m[2]).strip()] += 1
            self.hit("errorConstant", i, R.one(a, "r", "?"))
        if cell_s:
            for m in cell_s.finditer(b):
                self.other["textLikeError"] += 1
        for m in cell_f.finditer(b):
            attrs, f, text, value = m.groups()
            self.formulas += 1
            kinds = frozenset()
            si = re.search(rb"\bsi\s*=\s*[\"'](\d+)", f) if b"si" in f else None
            if text:
                kinds = cache.get(text)
                if kinds is None:
                    kinds = frozenset(self.classify(N.unescape(text), i))
                    if len(cache) < 500_000:
                        cache[text] = kinds
                if si:
                    shared[si[1]] = kinds
            elif si:
                kinds = shared.get(si[1], kinds)
            elif re.search(rb"\bdel[12]\s*=\s*[\"'](?:1|true)", f):
                kinds = frozenset({"brokenRef"})                     # a data table whose input cell was deleted
            error = None
            if b"t=" in attrs and re.search(rb"\bt=[\"']e[\"']", attrs):
                error = N.unescape(value or b"").strip()
                self.saved[error] += 1
                self.other["errorWithMetadata"] += b" vm=" in attrs
            elif value is None and not re.search(rb"\bt=[\"']str", attrs):
                self.other["noValue"] += 1
            elif b"t=" in attrs and b'"str"' in attrs and value and value[:1] == b"#" and N.unescape(value).strip() in ERRORS:
                self.other["textLikeError"] += 1
            if not kinds and error is None:
                continue
            ref = (re.search(rb"\br=[\"']([^\"']+)", attrs) or [b"", b"?"])[1].decode()
            for k in kinds:
                if isinstance(k, str):
                    self.hit(k, i, ref)
                elif k[0] == "gs":
                    self.hit("gs." + k[1], i, ref)
                    self.other["frozenErrorText"] += k[1] == "frozen" and (value or b"").strip().decode("utf-8", "replace") in ERRORS
                else:
                    {"link": self.links, "speed": self.speed, "fn": self.functions, "other": self.other}[k[0]][k[1]] += 1
            if error is not None:
                own = "brokenRef" in kinds or "brokenName" in kinds
                self.hit("saved." + error, i, ref)
                self.reason[error + (" own" if own else " computed")] += 1

    def outside(self, part, data, sheet):
        """Formulas out of the cells: rules, validations, sparklines, charts, tables, shapes, controls, pivots."""
        place = next((v for k, v in (("/charts/", "chart"), ("/chartex", "chart"), ("/tables/", "table"), ("/drawings/", "shape"),
                                     ("/ctrlprops/", "control"), ("/pivot", "pivot")) if k in "/" + part.lower()), "other")
        if data[:2] in (b"\xff\xfe", b"\xfe\xff"):
            data = data.decode("utf-16").encode()
        inside = None
        owner = {"cfrule": "rule", "conditionalformatting": "rule", "datavalidation": "validation", "datavalidations": "validation",
                 "sparkline": "sparkline", "sparklinegroups": "sparkline"}
        found = []
        for tag, text in TAG.findall(data):
            tag = tag.decode().lower()
            if tag in owner:
                inside = owner[tag]
            elif text.strip():
                found.append((inside or "other" if sheet is not None else place, text))
        found += [("control" if sheet is not None else place, a or b) for _, a, b in F_ATTR.findall(data) if a or b]
        for where, text in found:
            self.places[where, "formulas"] += 1
            for k in self.classify(N.unescape(text), sheet):
                if isinstance(k, str) or k[0] == "gs":
                    self.places[where, k if isinstance(k, str) else "gs." + k[1]] += 1
        for element, attr in REF_ATTR.findall(data):
            self.attrs[(element + b"@" + attr).decode()] += 1

    def record(self, addresses=False):
        def cells(v):
            if addresses:
                return {str(s + 1): {"count": c, "first": a} for s, (c, a) in sorted(v.items())}
            return {"cells": sum(c for c, _ in v.values()), "sheets": len(v)}
        if addresses:
            self.cells.pop("gs.textRussian", None)
            self.places = {k: v for k, v in self.places.items() if k[1] != "gs.textRussian"}
        origin = "export" if self.exported else "trace" if "gs.frozen" in self.cells else None
        if addresses and not origin:                              # GSHEET-001 says nothing of a book that is not Google's
            self.cells = {k: v for k, v in self.cells.items() if k[:3] != "gs."}
            self.places = {k: v for k, v in self.places.items() if k[1][:3] != "gs."}
            self.functions = {}
        places = collections.defaultdict(dict)
        for (where, kind), n in sorted(self.places.items()):
            if n and (kind != "formulas" or not addresses):
                places[where][kind] = n
        out = {"exported": self.exported, "origin": origin,
               "formulas": self.formulas, "cells": {k: cells(v) for k, v in sorted(self.cells.items())}, "places": dict(places),
               "constants": dict(self.constants), "reason": dict(self.reason), "links": {str(k): v for k, v in sorted(self.links.items())},
               "functions": dict(self.functions), "speed": dict(self.speed), "attributes": dict(self.attrs),
               "other": {k: v for k, v in self.other.items() if v}}
        return {k: v for k, v in out.items() if v not in ({}, None)}


def job(x):
    key, path = x
    t0, rec = time.time(), {"key": key, "size": os.path.getsize(path), "status": "ok"}
    try:
        with open(path, "rb") as f:
            if f.read(4) != b"PK\x03\x04":
                return {**rec, "status": "skip:notZip"}
        if P.Package(path).is_xlsb():
            return {**rec, "status": "skip:xlsb"}
        rec.update(Book(path).record())
    except Exception as e:                                                  # damaged samples of the open sets
        rec["status"] = f"error:{type(e).__name__}"
    rec["seconds"] = round(time.time() - t0, 1)
    return rec


def measure(source, out_path, workers):
    if os.path.isdir(source):
        names = sorted(os.path.relpath(os.path.join(d, f), source) for d, _, fs in os.walk(source) for f in fs if ".xl" in f.lower())
    else:
        names, source = [r["file"] for r in json.load(open(source))], os.path.dirname(os.path.abspath(source))
    done = {json.loads(x)["key"] for x in open(out_path)} if os.path.exists(out_path) else set()
    jobs = [(n, os.path.join(source, n)) for n in names if n not in done and os.path.exists(os.path.join(source, n))]
    jobs.sort(key=lambda j: -os.path.getsize(j[1]))                          # the longest first: they do not wait for each other
    with open(out_path, "a") as out, multiprocessing.Pool(workers) as pool:
        for rec in pool.imap_unordered(job, jobs):
            out.write(json.dumps(rec, ensure_ascii=False) + "\n")
            out.flush()


def summary(paths):
    for path in paths:
        rows = [json.loads(x) for x in open(path)]
        print(f"\n## {os.path.basename(path)}", dict(collections.Counter(r["status"] for r in rows)))
        ok = [r for r in rows if r["status"] == "ok"]
        for title, group in (("Google", [r for r in ok if r.get("origin")]), ("others", [r for r in ok if not r.get("origin")])):
            total, books = collections.Counter(), collections.Counter()

            def add(k, n):
                total[k] += n
                books[k] += 1
            for r in group:
                add("formulas", r.get("formulas", 0))
                for k, v in r.get("cells", {}).items():
                    add("cells " + k, v["cells"])
                for where, kinds in r.get("places", {}).items():
                    for k, n in kinds.items():
                        add(f"{where} {k}", n)
                for part in ("constants", "reason", "functions", "speed", "attributes", "other"):
                    for k, n in r.get(part, {}).items():
                        add(f"{part} {k}", n)
            print(f"-- {title}: {len(group)} books")
            for k in sorted(total):
                print(f"   {k:44} {total[k]:>10} in {books[k]} books")


if __name__ == "__main__":
    if sys.argv[1] == "report":
        print(json.dumps(Book(sys.argv[2]).record(True), ensure_ascii=False, indent=1))
    elif sys.argv[1] == "measure":
        measure(sys.argv[2], sys.argv[3], int(sys.argv[4]) if len(sys.argv) > 4 else 3)
    else:
        summary(sys.argv[2:])
