#!/usr/bin/env python3
"""GSHEET-002: the reference of the replacements of formulas, card section 2. Dev tool only, stdlib only, read-only.

    nice -n 15 python3 -I Tools/fixtures/make_gsheet002_reference.py FOLDER_OR_BOOK... > pairs.jsonl

Prints one line for every different formula of the cells in exports of Google with its answer. The texts are those of the
workbook, so the output of a private workbook must stay out of the repository. `XLOPT_GSHEET_PAIRS=pairs.jsonl` lets the
Swift tests compare themselves with it. Written from the card, not from the Swift code: a tree that is printed again,
where Swift edits the bytes in place.
"""
import json
import re
import sys
import zipfile
from pathlib import Path
from xml.parsers import expat

SAME = set("""MINIFS MAXIFS IFS SWITCH SEQUENCE LET LAMBDA MAP REDUCE SCAN BYROW BYCOL MAKEARRAY XLOOKUP XMATCH IFNA XOR DAYS
ISOWEEKNUM UNICHAR UNICODE ISFORMULA CEILING.MATH FLOOR.MATH FORECAST.LINEAR STDEV.S STDEV.P VAR.S VAR.P COVARIANCE.S
COVARIANCE.P MODE.SNGL MODE.MULT RANK.AVG RANK.EQ NORM.DIST NORM.INV NORM.S.DIST NORM.S.INV PERCENTILE.EXC PERCENTILE.INC
QUARTILE.EXC QUARTILE.INC""".split())
OTHER = {"TEXTJOIN": "numbersInText", "CONCAT": "numbersInText", "UNIQUE": "unique", "FORMULATEXT": "formulaText"}
OTHER.update(dict.fromkeys("VSTACK HSTACK TOCOL TOROW TAKE DROP CHOOSECOLS CHOOSEROWS WRAPROWS WRAPCOLS".split(), "blankCells"))
GOOGLE = set("""ARRAYFORMULA ARRAY_CONSTRAIN COUNTUNIQUE COUNTUNIQUEIFS FLATTEN GOOGLEFINANCE GOOGLETRANSLATE IMPORTDATA IMPORTFEED
IMPORTHTML IMPORTRANGE IMPORTXML ISEMAIL ISURL ISDATE JOIN QUERY REGEXMATCH SORTN SPARKLINE SPLIT IMAGE""".split())
# functions of Excel that neither table of the card has, as far as the open workbooks and the fixtures go
UNKNOWN = {"REGEXEXTRACT", "REGEXREPLACE", "SORTBY", "EXPAND", "RANDARRAY", "TEXTSPLIT", "NUMBERVALUE", "SHEET", "AGGREGATE"}
MISSING = {"ROUND": "0", "ROUNDUP": "0", "ROUNDDOWN": "0", "CEILING": "1", "FLOOR": "1", "NORM.S.DIST": "TRUE"}
EMPTY = {"IFERROR", "IFNA"}
# how many arguments Excel takes, in the words of its own help; the others take one or more
COUNT = {"NORM.DIST": (4, 4), "XLOOKUP": (3, 6), "XMATCH": (2, 4), "SEQUENCE": (1, 4)}
COUNT.update(dict.fromkeys("FORMULATEXT ISFORMULA ISOWEEKNUM UNICHAR UNICODE NORM.S.INV".split(), (1, 1)))
COUNT.update(dict.fromkeys("IFNA DAYS NORM.S.DIST COVARIANCE.S COVARIANCE.P PERCENTILE.INC PERCENTILE.EXC QUARTILE.INC QUARTILE.EXC BYROW BYCOL".split(), (2, 2)))
COUNT.update(dict.fromkeys("NORM.INV FORECAST.LINEAR REDUCE SCAN MAKEARRAY".split(), (3, 3)))
COUNT.update(dict.fromkeys("CEILING.MATH FLOOR.MATH UNIQUE TOCOL TOROW".split(), (1, 3)))
COUNT.update(dict.fromkeys("TAKE DROP WRAPROWS WRAPCOLS RANK.EQ RANK.AVG".split(), (2, 3)))
COUNT.update(dict.fromkeys("MAP CHOOSECOLS CHOOSEROWS IFS".split(), (2, 255)))
COUNT.update(dict.fromkeys("SWITCH TEXTJOIN MINIFS MAXIFS".split(), (3, 255)))
# what the person sees otherwise, by the reason
MEANS = {"emptyText": ["emptyText"], "sort": ["textOrder", "blankIsZero"], "braces": ["blankIsZero"], "blankCells": ["blankIsZero"],
         "unique": ["letterCase", "blankIsZero"], "numbersInText": ["numbersInText"], "formulaText": ["formulaLanguage"]}
ERRORS = {"#NULL!", "#DIV/0!", "#VALUE!", "#REF!", "#NAME?", "#NUM!", "#N/A"}
LOSS = ["none", "noticeable", "formula", "data"]
WORD = r"(?:[^\W]|[.$\\?])+"
TOKEN = re.compile(rf'''"(?:[^"]|"")*"|'(?:[^']|'')*'|\s+|{WORD}|.''', re.S)
CELL = re.compile(r"\$?([A-Za-z]{1,3})\$?([0-9]{1,7})")
AREA = re.compile(rf"(?:(?:'(?:[^'\[]|'')*'|{WORD})!)?({CELL.pattern})(?::({CELL.pattern}))?")
FROZEN = re.compile(r'IFERROR\(__xludf\.DUMMYFUNCTION\("((?:[^"]|"")*)"\),(.*)\)', re.S)


class Broken(Exception):
    pass


class Node:
    """kind: text, call, paren, brace. items: arguments; of braces, rows of arguments."""
    def __init__(self, kind, text="", items=()):
        self.kind, self.text, self.items = kind, text, list(items)


def parse(text):
    tokens, at = TOKEN.findall(text), 0

    def run(ends):
        nonlocal at
        out = []
        while at < len(tokens) and tokens[at] not in ends:
            t = tokens[at]
            at += 1
            if t == "(":
                items = listed(")")[0]
                if out and out[-1].kind == "text" and re.fullmatch(WORD, out[-1].text):
                    out[-1] = Node("call", out[-1].text, [] if len(items) == 1 and blank(items[0]) else items)
                else:
                    out.append(Node("paren", "", items))
            elif t == "{":
                out.append(Node("brace", "", listed("}")))
            elif t == "[":
                depth, s = 1, t
                while depth:
                    if at == len(tokens):
                        raise Broken
                    depth += (tokens[at] == "[") - (tokens[at] == "]")
                    s, at = s + tokens[at], at + 1
                out.append(Node("text", s))
            elif t in (")", "}", "]"):
                raise Broken
            else:
                out.append(Node("text", t))
        return out

    def listed(end):
        nonlocal at
        rows = [[]]
        while True:
            rows[-1].append(run((end, ",", ";") if end == "}" else (end, ",")))
            if at == len(tokens):
                raise Broken
            t = tokens[at]
            at += 1
            if t == end:
                return rows
            if t == ";":
                rows.append([])

    out = run(())
    return out


def blank(nodes):
    return all(n.kind == "text" and not n.text.strip() for n in nodes)


def plain(nodes):
    """The text of nodes that are only text; None: there is more."""
    return "".join(n.text for n in nodes).strip() if all(n.kind == "text" for n in nodes) else None


def printed(nodes):
    def one(n):
        if n.kind == "text":
            return n.text
        if n.kind == "brace":
            return "{" + ";".join(",".join(map(printed, row)) for row in n.items) + "}"
        return n.text + "(" + ",".join(map(printed, n.items)) + ")"
    return "".join(map(one, nodes))


def size(nodes):
    text = plain(nodes)
    m = text and AREA.fullmatch(text)
    if not m:
        return None
    def at(cell):
        c = CELL.fullmatch(cell)
        n = 0
        for x in c[1].upper():
            n = n * 26 + ord(x) - 64
        return n, int(c[2])
    a, b = at(m[1]), at(m[4] or m[1])
    return abs(a[0] - b[0]) + 1, abs(a[1] - b[1]) + 1


def text_format(code):
    bare = re.sub(r'\\.|"[^"]*"|\[[^\]]*\]', "", code.lower())
    if "general" in bare or re.search("[ymdhs]", bare):
        return True
    return not re.search("[гмдчс]", bare) and bool(re.search("[.,]", bare))


class Conversion:
    def __init__(self):
        self.loss, self.reasons, self.notices = 0, set(), set()
        self.stuck = self.unsure = self.names_unsure = self.closing = False

    def add(self, loss, reason):
        self.loss = max(self.loss, loss)
        self.reasons.add(reason)

    def nodes(self, nodes, scope):
        out = []
        for i, n in enumerate(nodes):
            if n.kind == "text":
                if n.text.lower() in scope:
                    near = [plain([x]) for x in nodes[i - 1:i] + nodes[i + 1:i + 2]]
                    if ":" in near or near[1:] and near[-1].startswith("["):
                        self.unsure = self.names_unsure = True
                    out.append("_xlpm." + n.text)
                else:
                    out.append(n.text)
            elif n.kind == "paren":
                out.append("(" + ",".join(self.nodes(x, scope) for x in n.items) + ")")
            elif n.kind == "brace":
                out.append(self.brace(n))
            else:
                out.append(self.call(n, scope))
        return "".join(out)

    def brace(self, n):
        if all(x.kind == "text" and re.fullmatch(r'"(?:[^"]|"")*"|\s+|[-+]|[0-9.]+(?:E[0-9]*)?|TRUE|FALSE|[#/!?]|N|A|REF|DIV|0|VALUE|NAME|NUM|NULL',
                                                 x.text, re.I) for row in n.items for item in row for x in item):
            return printed([n])
        sizes = [[size(item) for item in row] for row in n.items]
        if any(None in row or len({h for _, h in row}) != 1 for row in sizes) or len({sum(w for w, _ in row) for row in sizes}) != 1:
            self.stuck = True
            return ""
        self.add(2, "braces")
        self.closing = True
        def row(items):
            text = ",".join(map(printed, items))
            if len(items) == 1:
                return text
            return text[:len(text) - len(text.lstrip())] + "_xlfn.HSTACK(" + text.strip() + ")" + text[len(text.rstrip()):]
        if len(n.items) == 1:
            text = ",".join(map(printed, n.items[0]))
            return "_xlfn.HSTACK(" + text + ")" if len(n.items[0]) > 1 else text
        return "_xlfn.VSTACK(" + ",".join(map(row, n.items)) + ")"

    def call(self, n, scope):
        m = re.fullmatch(r"((?:_xl\w*?\.)*)(.*)", n.text, re.S | re.I)
        prefix, name, args = m[1], m[2].upper(), n.items
        if n.text.lower() in scope:
            self.unsure = self.names_unsure = True
        if name == "TEXT" and len(args) == 2:
            code = plain(args[1])
            if code and re.fullmatch(r'"(?:[^"]|"")*"', code) and text_format(code[1:-1].replace('""', '"')):
                self.notices.add("textFormat")
        if name in ("LAMBDA", "LET"):
            return self.names(n, prefix, name, scope)
        inside = lambda: ",".join(self.nodes(x, scope) for x in args)
        if prefix:
            return f"{n.text}({inside()})"
        text, count, known = inside(), len(args), name in SAME or name in OTHER
        if count == 1 and (name in MISSING or name in EMPTY):
            self.add(0 if name in MISSING else 2, "defaultArgument" if name in MISSING else "emptyText")
            self.closing |= not known
            text, count = text + "," + MISSING.get(name, '""'), 2
        if known:
            least, most = COUNT.get(name, (1, 255))
            if not least <= count <= most or name == "IFS" and count % 2 or name in ("MINIFS", "MAXIFS") and not count % 2:
                self.unsure = True
                self.notices.add("arguments")
                return ""
            self.add(int(name in OTHER), OTHER.get(name, "prefix"))
            return f"_xlfn.{n.text}({text})"
        if name in MISSING or name in EMPTY:
            return f"{n.text}({text})"
        if name == "SORT":
            return self.sort(n, scope)
        if name == "FILTER" or name == "INDEX" and len(args) == 1:
            self.stuck = True
        if name in GOOGLE:
            self.notices.add("image" if name == "IMAGE" else "googleFunction")
        if name == "__XLUDF.DUMMYFUNCTION":
            self.notices.add("unknownFrozen")
        if name in UNKNOWN:
            self.notices.add("unknownFunction")
        return f"{n.text}({inside()})"

    def sort(self, n, scope):
        head, rest = n.items[:1], [plain(x) for x in n.items[1:]]
        orders = {"TRUE": 1, "1": 1, "FALSE": -1, "0": -1}
        if not head or len(rest) % 2 or not all(re.fullmatch(r"0*[1-9][0-9]*", x or "") for x in rest[::2]) \
                or not all((x or "").upper() in orders for x in rest[1::2]):
            self.stuck = True
            return ""
        self.add(1, "sort")
        self.closing = True
        signs = [orders[x.upper()] for x in rest[1::2]]
        out = f"_xlfn._xlws.{n.text}({self.nodes(head[0], scope)}"
        raw = [printed(x) for x in n.items[1:]]
        lead = lambda s: s[:len(s) - len(s.lstrip())]
        tail = lambda s: s[len(s.rstrip()):]
        if len(signs) > 1:
            self.add(2, "sortOrder")
            out += "," + lead(raw[0]) + "{" + ",".join(rest[::2]) + "},{" + ",".join(map(str, signs)) + "}" + tail(raw[-1])
        elif signs == [-1]:
            self.add(2, "sortOrder")
            out += "," + raw[0] + "," + lead(raw[1]) + "-1" + tail(raw[1])
        elif signs:
            out += "," + ",".join(raw)
        return out + ")"

    def names(self, n, prefix, name, scope):
        args, own = n.items, set(scope)
        if name == "LET" and (len(args) < 3 or len(args) % 2 == 0):
            self.unsure = self.names_unsure = True
            return ""
        out = []
        if not prefix:
            self.add(0, "prefix")
        for i, a in enumerate(args[:-1]):
            if name == "LET" and i % 2:
                out.append(self.nodes(a, own))
                own.add(added)
                continue
            p = plain(a) or ""
            low = p.lower()
            if low.startswith("_xlpm."):
                out.append(printed(a))
                added = low
                continue
            address = re.fullmatch(r"r[0-9]*c[0-9]*|c", low) if low not in ("r", "c") else None
            if address and re.fullmatch(r"rc[0-9]+", low):
                address = None
            closing = bool(prefix) or low in ("r", "c") or bool(address)
            if not re.fullmatch(r"[^\W\d]\w*", p) or CELL.fullmatch(p) or p.upper() in ("TRUE", "FALSE") or address:
                self.unsure = self.names_unsure = True
                self.stuck |= closing
            self.closing |= closing
            self.add(0, "prefix")
            out.append(printed(a).replace(p, "_xlpm." + p) if p else "")
            added = low
            if name == "LAMBDA":
                own.add(low)
        body = self.nodes(args[-1], own) if args else ""
        return ("" if prefix else "_xlfn.") + n.text + "(" + ",".join(out + [body]) + ")"


# ------------------------------------------------------------------ section 2.3b: arrays in an ordinary formula

WHOLE = set("""SUM COUNT COUNTA AVERAGE AVERAGEA MIN MAX MINA MAXA PRODUCT MEDIAN MODE MODE.SNGL MODE.MULT STDEV STDEVP STDEVA
STDEVPA STDEV.S STDEV.P VAR VARP VARA VARPA VAR.S VAR.P SUMSQ DEVSQ AVEDEV GEOMEAN HARMEAN KURT SKEW GCD LCM MULTINOMIAL AND
OR XOR CONCAT TEXTJOIN SUMPRODUCT MMULT TRANSPOSE MINVERSE MDETERM FREQUENCY CORREL COVAR COVARIANCE.S COVARIANCE.P PEARSON RSQ
SLOPE INTERCEPT STEYX SUMX2MY2 SUMX2PY2 SUMXMY2 ROWS COLUMNS ROW COLUMN NPV TREND GROWTH LINEST LOGEST UNIQUE SORT SORTBY FILTER
TOCOL TOROW VSTACK HSTACK CHOOSECOLS CHOOSEROWS COUNTBLANK ISFORMULA FORMULATEXT ISREF AREAS""".split())
PARTLY = {name: rule for names, rule in {
    """INDEX LARGE SMALL PERCENTILE PERCENTILE.INC PERCENTILE.EXC QUARTILE QUARTILE.INC QUARTILE.EXC TRIMMEAN ZTEST PERCENTRANK
    COUNTIF OFFSET IRR MIRR TAKE DROP WRAPROWS WRAPCOLS EXPAND BYROW BYCOL""": lambda i: i == 0,
    "SUMIF AVERAGEIF": lambda i: i in (0, 2), "XIRR": lambda i: i < 2, "NETWORKDAYS WORKDAY": lambda i: i == 2,
    "VLOOKUP HLOOKUP MATCH XMATCH RANK RANK.EQ RANK.AVG CELL REDUCE SCAN": lambda i: i == 1,
    "LOOKUP XLOOKUP FORECAST FORECAST.LINEAR XNPV": lambda i: i in (1, 2),
    "SUBTOTAL": lambda i: i > 0, "AGGREGATE": lambda i: i > 1, "MAP": lambda i: True, "COUNTIFS": lambda i: i % 2 == 0,
    "SUMIFS AVERAGEIFS MINIFS MAXIFS": lambda i: i == 0 or i % 2 == 1}.items() for name in names.split()}
DYNAMIC = set("""SORT SORTBY UNIQUE FILTER SEQUENCE RANDARRAY VSTACK HSTACK TAKE DROP CHOOSECOLS CHOOSEROWS TOCOL TOROW WRAPROWS
WRAPCOLS EXPAND TEXTSPLIT MAP BYROW BYCOL SCAN MAKEARRAY""".split())
ARRAYS = DYNAMIC | set("TRANSPOSE MMULT MINVERSE MUNIT FREQUENCY LINEST LOGEST TREND GROWTH MODE.MULT".split())
ONE, LIST, OPEN, RANGE, ARRAY, NAMED, KEPT, CUT, MISSED = range(9)
LOOKUPS = {"XLOOKUP": (0,), "VLOOKUP": (0,), "HLOOKUP": (0,), "INDEX": (1, 2)}
KEEPING = set("""ABS ROUND ROUNDUP ROUNDDOWN INT TRUNC MOD SIGN SQRT POWER EXP LN LOG LOG10 CEILING FLOOR LEN LEFT RIGHT MID UPPER LOWER
TRIM SUBSTITUTE FIND SEARCH VALUE EXACT TEXT YEAR MONTH DAY WEEKDAY HOUR MINUTE DATE ISNUMBER ISTEXT ISBLANK ISERROR ISNA N COUNTIF
COUNTIFS SUMIF SUMIFS""".split())


class Arrays:
    """What a formula hands on, and whether Excel drops all but the first item where all are asked for."""
    def __init__(self):
        self.lost = self.sure = self.doubt = self.missed = False

    def nodes(self, nodes, names=None, typed=False, spill=False, whole=False, product=False):
        names, parts, signs, before = names or {}, [ONE], 0, None
        for i, n in enumerate(nodes):
            t = n.text
            if n.kind == "text" and re.fullmatch(r"[-+*/^&=<>%]+", t):
                parts.append(ONE)
                signs += 1
                before = None
                continue
            got = ONE
            if n.kind == "call":
                name = bare(t)
                if name == "LAMBDA":
                    before = n
                    continue
                got = self.call(n, name, names, spill, whole, product)
            elif n.kind == "paren":
                if before:
                    given = [self.nodes(x, names, False, spill, whole, product) for x in n.items]
                    own = {**names, **{key(p): bound(v) for p, v in zip(before.items[:-1], given)}}
                    got, before = self.nodes(before.items[-1], own, False, spill, whole, product), None
                else:
                    got = max([self.nodes(x, names, typed, spill, whole, product) for x in n.items] + [RANGE] * (len(n.items) > 1))
            elif n.kind == "brace":
                if live(n):
                    got = RANGE if len(n.items) == len(n.items[0]) == 1 else ARRAY
                elif len(n.items) > 1 or len(n.items[0]) > 1:
                    got = LIST
            elif t == ":" or t == ",":
                got = RANGE
            elif t.startswith("["):
                got = OPEN
            elif re.fullmatch(WORD, t) and not (nodes[i + 1:i + 2] and nodes[i + 1].text == "!"):
                got = names.get(t.lower().removeprefix("_xlpm."))
                if got is None:
                    got = ONE if CELL.fullmatch(t.replace("$", "")) or re.match("[0-9.]", t) or t.upper() in ("TRUE", "FALSE") else OPEN
            elif AREA.fullmatch(t):
                got = RANGE if ":" in t else ONE
            parts[-1] = max(parts[-1], got)
        if not signs:
            return parts[0]
        return max(ARRAY if typed and OPEN <= x <= ARRAY else self.one(x, spill, whole, product) for x in parts)

    def one(self, x, spill, whole, keeps):
        if x in (ONE, LIST, MISSED):
            return x
        if x >= ARRAY:
            return KEPT if keeps and x in (ARRAY, KEPT) else CUT
        if x == RANGE and whole:
            self.lost = True
            self.sure |= not keeps
            return KEPT if keeps else CUT
        self.doubt |= x > ONE
        if x == RANGE and spill:
            self.lost = self.sure = True
        return ONE

    def call(self, n, name, names, spill, whole, product):
        args, got, rest, on, missed = n.items, [], ONE, ONE, False
        if name == "LET":
            own = dict(names)
            for i in range(0, len(args) - 1, 2):
                own[key(args[i])] = bound(self.nodes(args[i + 1], own, False, spill, whole, product))
            return self.nodes(args[-1], own, False, spill, whole, product) if args else ONE
        spill, whole = spill or name in DYNAMIC, whole or name in ("FILTER", "SORT", "SUMPRODUCT", "INDEX")
        typed = name in ("SUMPRODUCT", "MMULT", "MDETERM", "MINVERSE", "LOOKUP", "INDEX", "FILTER")
        product = product or name == "SUMPRODUCT"
        first = {"IF": 1, "CHOOSE": 1, "IFS": 0, "SWITCH": 1}.get(name, 999)
        for i, a in enumerate(args):
            inner = [x for x in a if x.text.strip() or x.kind != "text"]
            if i == len(args) - 1 and len(inner) == 1 and inner[0].kind == "call" and bare(inner[0].text) == "LAMBDA":
                got.append(self.each(inner[0], name, got, names, spill, whole, product))
                continue
            array = name in WHOLE or name in PARTLY and PARTLY[name](i)
            if i in LOOKUPS.get(name, ()):
                x = self.nodes(a, names, False, spill, whole, product)
                got.append(x)
                if x in (LIST, ARRAY, NAMED, KEPT, CUT, MISSED) and not (name == "INDEX" and re.match(r"N\(\s*IF\(\s*1\s*,", printed(inner), re.I)
                                                                         and len(inner) == 1 and len(inner[0].items) == 1
                                                                         and len([y for y in inner[0].items[0] if y.text.strip()]) == 1) \
                        or x == RANGE and (whole or name[0] == "X"):
                    missed = True
                else:
                    rest = max(rest, self.one(x, spill, whole, False))
                continue
            x = self.nodes(a, names, typed and array, spill, whole, product and (not array or name == "SUMPRODUCT"))
            got.append(x)
            if array:
                bad = x == CUT or name == "TRANSPOSE" and x > LIST
                self.missed |= x == MISSED
                self.lost |= bad or x == KEPT
                self.sure |= bad
            elif i >= first and x in (OPEN, RANGE):
                on = max(on, x)
            else:
                columns = x == LIST and i == 2 and name in ("VLOOKUP", "HLOOKUP")
                rest = max(rest, self.one(ARRAY if columns else x, spill, whole, product and (columns or name in KEEPING)))
        if missed:
            return MISSED
        if rest in (KEPT, CUT, MISSED):
            return rest
        if name in ARRAYS:
            return ARRAY
        if name == "INDEX":
            numbers = [0 if blank(a) else int(plain(a)) if re.fullmatch("[0-9]+", plain(a) or "") else None for a in args[1:]]
            if not got or got[0] <= LIST or 0 in numbers:
                return got[0] if got and got[0] > LIST else ONE
            return ONE if got[0] < ARRAY or len(numbers) > 1 and None not in numbers else got[0]
        if name == "REDUCE":
            x = max(got[:1] + got[-1:] + [ONE])
            return {NAMED: ARRAY, KEPT: CUT}.get(x, x)
        return OPEN if name in ("OFFSET", "INDIRECT") else max(on, rest)

    def each(self, n, name, got, names, spill, whole, product):
        own = dict(names)
        inside = makes(n)
        for i, p in enumerate(n.items[:-1]):
            sums = name in ("REDUCE", "SCAN") and i == 0 and (not got or got[0] > LIST or inside)
            own[key(p)] = NAMED if name in ("BYROW", "BYCOL") or sums else ONE
        return self.nodes(n.items[-1], own, False, spill, whole, product) if n.items else ONE


def bound(x):
    return {ARRAY: NAMED, KEPT: CUT}.get(x, x)


def live(brace):
    """Not only constants."""
    return any(x.kind != "text" or not re.fullmatch(r"[-+0-9.\sE]*|\"[^\"]*\"|TRUE|FALSE|#.*", x.text, re.I)
               for row in brace.items for cell in row for x in cell)


def makes(n):
    """Whether an array is made somewhere inside."""
    if n.kind == "call" and bare(n.text) in ARRAYS or n.kind == "brace" and live(n) and len(sum(n.items, [])) > 1:
        return True
    inner = [x for row in n.items for cell in row for x in cell] if n.kind == "brace" else [x for a in n.items for x in a]
    return any(map(makes, inner))


def bare(name):
    return re.sub(r"^(?:_xl\w*?\.)*", "", name, flags=re.I).upper()


def key(nodes):
    return (plain(nodes) or "").lower().removeprefix("_xlpm.")


def arrays(nodes, group=False):
    a = Arrays()
    wide = a.nodes(nodes, whole=group) >= ARRAY
    if a.missed:
        return "missed", False
    if group:
        return None, False
    return ("unclear" if a.doubt else "array" if a.sure else "precaution") if a.lost else None, wide


def constant(text):
    if re.fullmatch(r'"(?:[^"]|"")*"', text, re.S):
        return "str", text[1:-1].replace('""', '"')
    if text.upper() in ("TRUE", "FALSE"):
        return "b", str(int(text.upper() == "TRUE"))
    if re.fullmatch(r"-?[0-9]*\.?[0-9]+(?:E[+-]?[0-9]+)?|-?[0-9]+\.", text, re.I):
        return "n", text
    return None


def answer(formula, kind, value, group=False, shared=False):
    """The answer of the card with the working decisions 1 = A, 2 = A, 3 = only show. value None: no saved value."""
    def out(result, after=None, loss=None, reasons=(), notices=(), closes=False, array=False, wide=False):
        means = {word for r in reasons for word in MEANS.get(r, ())} if result == "formula" else ()
        return {"result": result, "after": after, "loss": loss, "reasons": sorted(reasons), "notices": sorted(notices),
                "closes": closes, "consequences": sorted(means), "array": array, "wide": wide}

    m = FROZEN.fullmatch(formula)
    fallback = m and constant(m[2])
    if fallback:
        same = value is not None and (fallback == (kind, value) or fallback[0] == kind == "n" and float(fallback[1]) == float(value))
        if not same or group:
            return out("unchanged", notices=["unknownFrozen"])
        rest = m[1] == '""COMPUTED_VALUE""'
        reason = "frozenRest" if rest else "frozen"
        if kind == "str" and value in ERRORS:
            return out("error", loss="data", reasons=[reason, "frozenError"])
        return out("value", loss="none" if rest else "formula", reasons=[reason])
    c = Conversion()
    try:
        after = c.nodes(parse(formula), frozenset())
        use, wide = arrays(parse(formula), group and not shared)
    except Broken:
        return out("unchanged", notices=["unreadable"])
    if use == "precaution" and not c.reasons:
        use = None
    array = use in ("array", "precaution") and not shared and bool(c.reasons)
    if use and not array:
        c.unsure = True
        c.notices.add("unreadable")
    if c.unsure:
        if c.names_unsure:
            c.notices.add("parameters")
        c.stuck |= c.closing
    if c.stuck:
        return out("impossible") if value is None or kind == "e" else out("value", loss="formula", reasons=["noEquivalent"], closes=True)
    if c.unsure or not c.reasons:
        return out("unchanged", notices=c.notices)
    return out("formula", after, LOSS[c.loss], c.reasons, c.notices, c.closing, array, array and wide)


# ------------------------------------------------------------------ the formulas of real workbooks

MAC = ("urn:schemas-microsoft-com:mac:vml", "http://schemas.microsoft.com/office/mac/excel/2008/main")


def cells(path):
    """(formula, type, value, group, shared) of the formulas of an export."""
    with zipfile.ZipFile(path) as z:
        names = z.namelist()
        head = z.open("xl/workbook.xml").read(8192).decode("utf-8", "replace")
        export = all(x in head for x in MAC) and "docProps/app.xml" not in names
        for info in z.infolist():
            if not info.filename.startswith("xl/worksheets/") or not info.filename.endswith(".xml"):
                continue
            if info.file_size > 1 << 30 or info.file_size > 2000 * max(info.compress_size, 1):
                raise Broken
            found, state = [], {}
            p = expat.ParserCreate(namespace_separator="}")
            p.buffer_text = True

            def doctype(*_):
                raise Broken

            def start(tag, attrs):
                name = tag.rsplit("}", 1)[-1]
                if name == "c":
                    state.clear()
                    state.update(t=attrs.get("t", "n"), v=None, f=None, g=False, s=False)
                elif name in ("f", "v") and "t" in state:
                    state["text"] = []
                    if name == "f":
                        state["g"] = attrs.get("t", "normal") != "normal"
                        state["s"] = attrs.get("t") == "shared"

            def end(tag):
                name = tag.rsplit("}", 1)[-1]
                if name in ("f", "v") and "text" in state:
                    state[name] = "".join(state.pop("text"))
                elif name == "c" and state.get("f"):
                    found.append((state["f"], state["t"], state["v"], state["g"], state["s"]))

            p.StartDoctypeDeclHandler, p.StartElementHandler, p.EndElementHandler = doctype, start, end
            p.CharacterDataHandler = lambda s: state["text"].append(s) if "text" in state else None
            p.ParseFile(z.open(info))
            for f in found:
                if export or "DUMMYFUNCTION" in f[0]:
                    yield f


def main():
    paths = []
    for a in map(Path, sys.argv[1:]):
        paths += sorted(a.rglob("*.xls[xm]")) if a.is_dir() else [a]
    seen, count, books, refused = set(), 0, 0, 0
    for path in paths:
        try:
            found = list(cells(path))
        except Exception:   # no text of the error: it could repeat the file
            refused += 1
            continue
        books += bool(found)
        for f in found:
            count += 1
            if f in seen:
                continue
            seen.add(f)
            print(json.dumps({"f": f[0], "t": f[1], "v": f[2], "group": f[3], "shared": f[4], **answer(*f)}, ensure_ascii=False))
    print(f"books read {len(paths) - refused}, with formulas {books}, not read {refused}; formulas {count}, different {len(seen)}",
          file=sys.stderr)


if __name__ == "__main__":
    main()
