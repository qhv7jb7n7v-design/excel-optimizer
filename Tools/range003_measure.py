#!/usr/bin/env python3
"""RANGE-003 (duplicate conditional formatting rules): reference plan, edited sheet, L2-style check, measurement.

Dev tool only, stdlib only, read-only (python3 -I). The source workbook is never written.

  plan(path)            -> per sheet: rules, removed rules with the survivor, kept duplicates with reasons
  edited_sheet(...)     -> bytes of the sheet after RANGE-003 (fixtures and checks only)
  verify(path, plan)    -> errors (empty = passed): the ordered list of effective rules is the same for every cell

  python3 -I Tools/range003_measure.py plan <book>
  python3 -I Tools/range003_measure.py measure <manifest.json> <out.jsonl> [workers]     # appends, skips done books
  python3 -I Tools/range003_measure.py summary <out.jsonl>

Output holds numbers, addresses and corpus keys only; run plan on private books only for local use.
Rules: techcard RANGE-003, п. 2. The part after sheetData is parsed with expat (byte offsets), the product uses SAX2.
"""
import json
import os
import re
import sys
import time
from xml.parsers import expat

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import range001_measure as R  # noqa: E402

P = R.P
NS_MAIN = {"http://schemas.openxmlformats.org/spreadsheetml/2006/main", "http://purl.oclc.org/ooxml/spreadsheetml/main"}
NS_X14 = "http://schemas.microsoft.com/office/spreadsheetml/2009/9/main"
NS_XM = "http://schemas.microsoft.com/office/excel/2006/main"
MAX_ROW, MAX_COL = 1048576, 16384
MAX_RANGES = 8192                      # MS-XLSB BrtBeginConditionalFormatting14: more needs the x14 form
CELL_TYPES = {"expression", "cellIs", "containsText", "notContainsText", "beginsWith", "endsWith", "containsBlanks",
              "notContainsBlanks", "containsErrors", "notContainsErrors", "timePeriod"}
COPY_TYPES = {"duplicateValues", "uniqueValues", "top10", "aboveAverage"}      # exact copies may go (п. 2.5)
RANGE_TYPES = {"duplicateValues", "uniqueValues", "top10", "aboveAverage", "colorScale", "dataBar", "iconSet"}
DEFAULTS = {"stopIfTrue": "0", "aboveAverage": "1", "percent": "0", "bottom": "0", "equalAverage": "0"}
BOOLS = set(DEFAULTS)
RANDOM = re.compile(r"(?<![\w.])(?:RAND|RANDBETWEEN|_xlfn\.RANDARRAY)\(", re.I)
START_TAG = re.compile(rb"<[^\s/>]+(?:[^>\"']|\"[^\"]*\"|'[^']*')*?(/?)>")
SQREF = re.compile(rb"(?<=\s)sqref\s*=\s*(?:\"([^\"]*)\"|'([^']*)')")

# ---------------------------------------------------------------- formulas: relative references

TOKEN = re.compile(r"""
  (?P<str>"(?:[^"]|"")*") | (?P<sheet>'(?:[^']|'')*'!) | (?P<ext>\[) | (?P<err>\#(?:REF!|N/A|DIV/0!|VALUE!|NAME\?|NUM!|NULL!))
 |(?P<cols>\$?[A-Za-z]{1,3}:\$?[A-Za-z]{1,3}(?![\w.(\\!?]))
 |(?P<rows>\$?\d{1,7}:\$?\d{1,7}(?![\w.]))
 |(?P<ref>\$?[A-Za-z]{1,3}\$?[1-9]\d{0,6}(?![\w.(\\!?]))
 |(?P<word>[\w.\\?$]+) | (?P<other>[^'"\w])""", re.X)


class Unreadable(ValueError):
    pass


def tokens(text):
    pos, out = 0, []
    while pos < len(text):
        m = TOKEN.match(text, pos)
        if not m or m.lastgroup == "ext":
            raise Unreadable(text[pos:pos + 1])
        out.append((m.lastgroup, m.group(0)))
        pos = m.end()
    return out


REF_PARTS = re.compile(r"(\$?)([A-Za-z]{1,3})(\$?)(\d+)$")


def axis(dollar, value, base, limit):
    """('=', n) absolute | ('+', n) offset from the base cell. No wrap-around: -1 and 16383 stay different."""
    if not 1 <= value <= limit:
        raise Unreadable("reference out of the sheet")
    return ("=", value) if dollar else ("+", value - base)


def relative_form(text, base):
    """Formula as tokens with references relative to base (r, c): equal forms = equal formulas in every cell."""
    out = []
    for kind, t in tokens(text):
        if kind == "ref":
            d1, col, d2, row = REF_PARTS.match(t).groups()
            if R.col_num(col) > MAX_COL or int(row) > MAX_ROW:
                out.append(("word", t))                       # LOG10-like name, not a cell
                continue
            out.append(("ref", axis(d2, int(row), base[0], MAX_ROW), axis(d1, R.col_num(col), base[1], MAX_COL)))
        elif kind in ("cols", "rows"):
            a, b = t.split(":")
            num, k, lim = (R.col_num, 1, MAX_COL) if kind == "cols" else (int, 0, MAX_ROW)
            out.append((kind,) + tuple(axis("$" in x, num(x.replace("$", "")), base[k], lim) for x in (a, b)))
        else:
            out.append((kind, t))
    return tuple(out)


def rel_axes(form):
    """(uses relative rows, uses relative columns)."""
    rows = any(k[0] == "ref" and k[1][0] == "+" or k[0] == "rows" and "+" in (k[1][0], k[2][0]) for k in form)
    cols = any(k[0] == "ref" and k[2][0] == "+" or k[0] == "cols" and "+" in (k[1][0], k[2][0]) for k in form)
    return rows, cols


# ---------------------------------------------------------------- cell sets

def subtract(rects, cut):
    out = []
    for r1, c1, r2, c2 in rects:
        a1, b1, a2, b2 = max(r1, cut[0]), max(c1, cut[1]), min(r2, cut[2]), min(c2, cut[3])
        if a1 > a2 or b1 > b2:
            out.append((r1, c1, r2, c2))
            continue
        if r1 < a1:
            out.append((r1, c1, a1 - 1, c2))
        if a2 < r2:
            out.append((a2 + 1, c1, r2, c2))
        if c1 < b1:
            out.append((a1, c1, a2, b1 - 1))
        if b2 < c2:
            out.append((a1, b2 + 1, a2, c2))
    return out


def minus(a, b):
    for cut in b:
        if not a:
            break
        a = subtract(a, cut)
    return a


def canonical(rects):
    """The same cells always give the same tuple: row bands with joined column intervals."""
    marks = sorted({r[0] for r in rects} | {r[2] + 1 for r in rects})
    out = []
    for lo, hi in zip(marks, marks[1:]):
        spans = []
        for a, b in sorted((r[1], r[3]) for r in rects if r[0] <= lo and hi - 1 <= r[2]):
            if spans and a <= spans[-1][1] + 1:
                spans[-1][1] = max(spans[-1][1], b)
            else:
                spans.append([a, b])
        spans = tuple(map(tuple, spans))
        if out and out[-1][1] == lo - 1 and out[-1][2] == spans:
            out[-1] = (out[-1][0], hi - 1, spans)
        elif spans:
            out.append((lo, hi - 1, spans))
    return tuple(out)


def add_rect(rects, new):
    """Append a disjoint rectangle, joining whole shared edges; the joined rectangle keeps the earliest place."""
    rects, at = list(rects), len(rects)
    while True:
        i = next((k for k, a in enumerate(rects) if joins(a, new)), None)
        if i is None:
            return rects[:at] + [new] + rects[at:]
        a = rects.pop(i)
        new = (min(a[0], new[0]), min(a[1], new[1]), max(a[2], new[2]), max(a[3], new[3]))
        at = i if at > len(rects) else min(i, at)


def joins(a, b):
    return (a[1] == b[1] and a[3] == b[3] and (a[2] + 1 == b[0] or b[2] + 1 == a[0])) or \
           (a[0] == b[0] and a[2] == b[2] and (a[3] + 1 == b[1] or b[3] + 1 == a[1]))


def base_of(rects):
    """The base cell: top-left of the bounding box of all ranges (checked in Excel 16.118, techcard 2.2)."""
    return min(r[0] for r in rects), min(r[1] for r in rects)


# ---------------------------------------------------------------- sheet model

class El:
    __slots__ = ("ns", "tag", "attrs", "kids", "start", "end", "text", "open_end")


def parse_tail(root_tag, tail):
    """Tree of everything after sheetData with byte offsets into tail."""
    data, shift = root_tag + tail, len(root_tag)
    p = expat.ParserCreate("UTF-8", namespace_separator=" ")
    p.buffer_text = True
    top, stack = El(), []
    top.kids = []

    def start(name, attrs):
        e = El()
        e.ns, _, e.tag = name.rpartition(" ")
        e.attrs, e.kids, e.text = attrs, [], ""
        i = p.CurrentByteIndex
        m = START_TAG.match(data, i)
        e.start, e.open_end = i - shift, m.end() - shift
        e.end = e.open_end if m.group(1) else None
        (stack[-1] if stack else top).kids.append(e)
        stack.append(e)

    def end(_n):
        e = stack.pop()
        if e.end is None:
            e.end = data.index(b">", p.CurrentByteIndex) + 1 - shift

    def text(t):
        stack[-1].text += t

    def dtd(*_a):
        raise ValueError("DTD is forbidden")
    p.StartElementHandler, p.EndElementHandler, p.CharacterDataHandler, p.StartDoctypeDeclHandler = start, end, text, dtd
    p.Parse(data, True)
    return top.kids[0]


def canon(e):
    a = "".join(f' {k}="{v}"' for k, v in sorted(e.attrs.items()))
    return f"<{e.ns} {e.tag}{a}>{e.text if not e.kids else ''}" + "".join(map(canon, e.kids)) + "</>"


class Rule:
    """One main-namespace cfRule; `rects` changes while duplicates are merged."""

    def __init__(self, el, block, dxfs):
        self.el, self.block, self.alive, self.changed = el, block, True, False
        self.rects, self.type = list(block.rects), el.attrs.get("type", "")
        self.priority = int(el.attrs["priority"])
        self.formulas = [k.text for k in el.kids if k.tag == "formula" and k.ns in NS_MAIN]
        self.ext = any(k.tag == "extLst" for k in el.kids)
        a = {k: v for k, v in el.attrs.items() if k != "priority"}
        for k, d in DEFAULTS.items():
            v = {"true": "1", "false": "0"}.get(a.get(k, d), a.get(k, d))
            a.pop(k, None)
            if v != d:
                a[k] = v
        if "dxfId" in a:
            i = a["dxfId"]
            a["dxfId"] = dxfs[int(i)] if i.isdigit() and int(i) < len(dxfs) else "index " + i
        self.shape = (tuple(sorted(a.items())), tuple(canon(k) for k in el.kids if k.tag != "formula"))
        self.why = None                                       # reason why it can never be merged
        if self.type not in CELL_TYPES:
            self.why = "wholeRangeRule" if self.type in RANGE_TYPES else "unknownType"
        elif block.pivot:
            self.why = "pivot"
        elif self.ext or block.ext:
            self.why = "extension"
        elif any(RANDOM.search(f) for f in self.formulas):
            self.why = "randomFunction"
        self.forms = None
        try:
            self.forms = tuple(relative_form(f, base_of(self.rects)) for f in self.formulas)
        except Unreadable:
            self.why = self.why or "unreadableFormula"
        self.rel = tuple(map(any, zip(*(rel_axes(f) for f in self.forms)))) if self.forms and self.formulas \
            else (False, False)

    def key(self):
        return self.shape, self.forms


class Block:
    def __init__(self, el):
        self.el, self.rects = el, R.parse_sqref(el.attrs.get("sqref", ""))
        self.pivot = el.attrs.get("pivot", "0") in R.TRUE
        self.ext = any(k.tag == "extLst" for k in el.kids)
        self.rules = []


class Sheet:
    def __init__(self, data, dxfs):
        if data[:2] in (b"\xff\xfe", b"\xfe\xff"):
            raise ValueError("UTF-16 sheet")
        m = [x for x in re.finditer(rb"</(?:[\w.\-]+:)?sheetData\s*>|<(?:[\w.\-]+:)?sheetData\s*/>", data)]
        self.data, self.cut = data, m[-1].end() if m else len(data)
        root = re.search(rb"<(?:[\w.\-]+:)?worksheet\b(?:[^>\"']|\"[^\"]*\"|'[^']*')*>", data[:1 << 20])
        if not root or not m:
            raise ValueError("no worksheet/sheetData")
        self.load(root.group(0), data[self.cut:], dxfs)

    def load(self, root_tag, tail, dxfs):
        self.root_tag, self.tail = root_tag, tail
        ws = parse_tail(root_tag, tail)
        self.blocks, self.x14, self.odd = [], [], False
        for e in ws.kids:
            if e.tag == "conditionalFormatting" and e.ns in NS_MAIN:
                b = Block(e)
                if not b.rects:
                    raise ValueError("sqref")
                b.rules = [Rule(k, b, dxfs) for k in e.kids if k.tag == "cfRule"]
                self.blocks.append(b)
            else:
                self.outside(e)
        self.rules = [r for b in self.blocks for r in b.rules]
        ids = {k.text.strip() for r in self.rules for e in r.el.kids if e.tag == "extLst" for k in deep(e) if k.tag == "id"}
        self.x14 = [(p, rects, c, i in ids) for p, rects, c, i in self.x14]
        self.x14 = [x for x in self.x14 if not (x[3] and x[0] is None)]     # the pair's priority is on the main rule

    def outside(self, e):
        for k in [e] + list(deep(e)):
            if k.tag != "conditionalFormatting":
                continue
            if k.ns != NS_X14:
                self.odd = True                               # e.g. inside mc:AlternateContent
                continue
            rects = R.parse_sqref(next((s.text for s in k.kids if s.tag == "sqref"), ""))
            for r in k.kids:
                if r.tag == "cfRule":
                    p = r.attrs.get("priority")
                    self.x14.append((int(p) if p else None, rects, canon(r), r.attrs.get("id")))


def deep(e):
    for k in e.kids:
        yield k
        yield from deep(k)


def dxfs_of(pkg):
    main = (pkg.main or "").lower()
    st = next((r[4] for r in pkg.rels if r[1].lower() == main and r[3] in R.RT_STYLES and not r[5] and r[4]), None)
    if not st or st.lower() not in pkg.parts_ci:
        return []
    ss = R.child(R.tree(pkg.read(pkg.parts_ci[st.lower()], R.MAX_STYLES)), "styleSheet")
    node = R.child(ss, "dxfs")
    return [d.canon() for d in node.kids if d.tag == "dxf"] if node else []


def pivot_priorities(pkg, sheet):
    out = set()
    for r in pkg.rels:
        if r[1].lower() == sheet.lower() and r[3] in R.RT_PIVOT and r[4] and r[4].lower() in pkg.parts_ci:
            for n in R.walk_tree(R.tree(pkg.read(pkg.parts_ci[r[4].lower()], R.MAX_SIDE_PART))):
                if n.tag == "conditionalFormat" and "priority" in n.attrs:
                    out.add(int(n.attrs["priority"]))
    return out


# ---------------------------------------------------------------- decisions (techcard п. 2.4)

class Overlap:
    """Rules by row bucket: who covers these cells."""
    STEP = 64

    def __init__(self, items):
        self.b, self.wide = {}, []
        for it in items:
            self.add(it, it[1])

    def add(self, item, rects):
        for r in rects:
            if (r[2] - r[0]) // self.STEP > 200:
                self.wide.append((r, item))
            else:
                for k in range(r[0] // self.STEP, r[2] // self.STEP + 1):
                    self.b.setdefault(k, []).append((r, item))

    def hits(self, rects):
        for q in rects:
            ks = range(q[0] // self.STEP, q[2] // self.STEP + 1)
            keys = ks if len(ks) < len(self.b) else [k for k in self.b if k in ks]
            for lst in [self.b.get(k, ()) for k in keys] + [self.wide]:
                for r, item in lst:
                    if r[0] <= q[2] and q[0] <= r[2] and r[1] <= q[3] and q[1] <= r[3]:
                        yield item


def same_cells(a, b):
    return not minus(list(a), b) and not minus(list(b), a)


def rule_key(r):
    """None: the rule is never compared, so it is unlike any other."""
    return r.key() if not r.why else (r.shape, tuple(r.formulas)) if comparable(r) else None


def comparable(r):
    return not r.why or (r.why == "wholeRangeRule" and r.type in COPY_TYPES
                         and not r.ext and not r.block.ext and not r.block.pivot)


def is_tied(block):
    """Two different rules of one element share a priority: Excel's order of them depends on the number
    of rules on the sheet."""
    first = {}
    for r in block.rules:
        s = first.setdefault(r.priority, r)
        if s is not r and (rule_key(s) is None or rule_key(s) != rule_key(r)):
            return True
    return False


def decide(sheet, pivot_prio=(), exact_copies=True):
    """Marks merged rules dead, extends survivors. Returns [(removed, survivor, how)], [(rule, reason)]."""
    removed, kept = [], []
    if sheet.odd:
        return removed, [(r, "unexpectedMarkup") for r in sheet.rules]
    where = Overlap([((r.priority, r), r.rects) for r in sheet.rules]
                    + [((p, None), rects) for p, rects, _, _ in sheet.x14])
    # Overlap items are ((priority, rule), rects) tuples; `rects` of a grown survivor is re-added below
    groups, whole = {}, {}
    for r in sheet.rules:
        if r.priority in pivot_prio and (not r.why or comparable(r)):
            r.why = "pivot"
    ps = [p for p, _, _, _ in sheet.x14 if p is not None]
    tied = len(ps) != len(set(ps)) or any(is_tied(b) for b in sheet.blocks)     # then the whole sheet stays
    seen = set()                                               # keys met
    for r in sorted(sheet.rules, key=lambda r: (r.priority, r.el.start)):
        if tied and (r.why != "wholeRangeRule" or comparable(r)):
            k = rule_key(r)
            if k is not None:
                if k in seen:
                    kept.append((r, "ruleBetween"))
                seen.add(k)
            continue
        if r.why == "wholeRangeRule" and not r.ext and not r.block.ext and not r.block.pivot:
            k = (r.shape, tuple(r.formulas))
            first = next((s for s in whole.get(k, []) if same_cells(s.rects, r.rects)), None)
            if first and exact_copies and r.type in COPY_TYPES:
                r.alive = False
                removed.append((r, first, "exactCopy"))
            else:
                if k in whole:
                    kept.append((r, "wholeRangeRule"))
                whole.setdefault(k, []).append(r)
            continue
        if r.why:
            continue
        reason = None
        for s in groups.get(r.key(), []):
            how = try_merge(s, r, where)
            if how in ("covered", "extended"):
                r.alive = False
                removed.append((r, s, how))
                reason = None
                break
            reason = reason or how
        if r.alive:
            if reason:
                kept.append((r, reason))
            groups.setdefault(r.key(), []).append(r)
    return removed, kept


def try_merge(s, r, where):
    fresh = minus(list(r.rects), s.rects)
    if not fresh:
        return "covered"                                       # every cell already has the same rule earlier
    for (prio, other), _ in where.hits(fresh):
        if other is s or other is r or (other is not None and not other.alive):
            continue
        if other is not None and not other.why and other.key() == r.key():
            continue                                           # a repeat of r: the list without repeats is the same
        if prio is None or s.priority <= prio <= r.priority:
            return "ruleBetween"
    rects = list(s.rects)
    for f in fresh:
        rects = add_rect(rects, f)
    if any(base_of(s.rects)[i] != base_of(rects)[i] for i in (0, 1) if s.rel[i]):
        return "baseCellMoves"
    if len(rects) > MAX_RANGES:
        return "tooManyRanges"
    s.rects, s.changed = rects, True
    where.add(((s.priority, s), fresh), fresh)
    return "extended"


def sqref_text(rects):
    def one(r):
        if r[0] == 1 and r[2] == MAX_ROW:
            return f"{R.col_letters(r[1])}1:{R.col_letters(r[3])}{MAX_ROW}"
        return R.ref_text(*r)
    return " ".join(map(one, rects))


def edited_tail(sheet):
    """Tail with the edits: cut rules and empty blocks, new sqref, split blocks (techcard п. 7)."""
    out, pos, t = [], 0, sheet.tail
    for b in sheet.blocks:
        live = [r for r in b.rules if r.alive]
        if len(live) == len(b.rules) and not any(r.changed for r in live):
            continue
        out.append(t[pos:b.el.start])
        pos = b.el.end
        open_tag, close = t[b.el.start:b.el.open_end], t[b.el.kids[-1].end:b.el.end].lstrip()
        m = SQREF.search(open_tag)
        a, z = m.span(1) if m.group(1) is not None else m.span(2)
        sets = {}
        for r in live:
            sets.setdefault(sqref_text(r.rects) if r.changed else None, []).append(r)
        if not live:
            continue
        for text, rules in sets.items():                       # None (unchanged sqref) keeps its bytes
            tag = open_tag if text is None else open_tag[:a] + text.encode() + open_tag[z:]
            if len(sets) == 1:                                 # cut rules in place, keep the other bytes
                body, p = b"", b.el.open_end
                for r in b.rules:
                    if not r.alive:
                        body += t[p:r.el.start]
                        p = r.el.end
                out.append(tag + body + t[p:b.el.end])
            else:
                out.append(tag + b"".join(t[r.el.start:r.el.end] for r in rules) + close)
    return b"".join(out) + t[pos:]


def edited_sheet(sheet):
    return sheet.data[:sheet.cut] + edited_tail(sheet)


# ---------------------------------------------------------------- L2-style check: ordered rules of every cell

def absolute_text(text, base, cell):
    """The formula as cell sees it."""
    out = []
    for t in relative_form(text, base):
        out.append(tuple((x[0] == "=" and x[1]) or x[1] + cell[i if t[0] == "ref" else t[0] == "cols"]
                         if isinstance(x, tuple) else x for i, x in enumerate(t[1:])) if t[0] in ("ref", "cols", "rows")
                   else t[1])
    return tuple(out)


def cell_view(rules, x14, cell):
    seq = []
    for r in rules:
        if any(q[0] <= cell[0] <= q[2] and q[1] <= cell[1] <= q[3] for q in r.rects):
            if r.type in CELL_TYPES and r.forms is not None:
                seen = tuple(absolute_text(f, base_of(r.rects), cell) for f in r.formulas)
            else:
                seen = (tuple(r.formulas), canonical(r.rects))
            seq.append((r.priority, (r.shape, seen)))
    seq += [(p if p is not None else -1, c) for p, rects, c, _ in x14
            if any(q[0] <= cell[0] <= q[2] and q[1] <= cell[1] <= q[3] for q in rects)]
    out, seen = [], set()
    for _, k in sorted(seq, key=lambda q: q[0]):               # a later repeat of an identical rule adds nothing
        if k not in seen:
            seen.add(k)
            out.append(k)
    return out


def corner_cells(rules, x14, limit):
    """A cell of every zone where the set of covering ranges is constant (corners just inside and outside ranges)."""
    rows, cols = {1}, {1}
    for rects in [r.rects for r in rules] + [x[1] for x in x14]:
        for q in rects:
            rows |= {q[0], min(q[2] + 1, MAX_ROW)}
            cols |= {q[1], min(q[3] + 1, MAX_COL)}
    rows, cols = sorted(rows), sorted(cols)
    n = len(rows) * len(cols)
    step = 1 if n <= limit else n // limit + 1
    while step > 1 and len(cols) % step == 0:
        step += 1
    for i in range(0, n, step):
        yield rows[i // len(cols)], cols[i % len(cols)]


def verify_sheet(old, new, limit=10 ** 9):
    errs = []
    if old.data[:old.cut] != new.data[:new.cut]:
        errs.append("bytes before the end of sheetData changed")

    def rest(s):
        out, p = [], 0
        for b in s.blocks:
            out.append(s.tail[p:b.el.start])
            p = b.el.end
        return b"".join(out) + s.tail[p:]
    if rest(old) != rest(new):
        errs.append("bytes outside conditionalFormatting changed")
    order = lambda s: [([r.rects for r in b.rules[:1]], [(r.priority, r.type, tuple(r.formulas), r.shape) for r in b.rules])
                       for b in s.blocks]
    if any(len({r.shape + tuple(r.formulas) for r in b.rules if r.priority == p}) > 1
           for s in (old, new) for b in s.blocks for p in {r.priority for r in b.rules}) and order(old) != order(new):
        errs.append("different rules of one element share a priority, and the rules changed")
    if [x[:3] for x in old.x14] != [x[:3] for x in new.x14]:
        errs.append("x14 rules changed")
    for cell in corner_cells(old.rules, old.x14, limit):
        if cell_view(old.rules, old.x14, cell) != cell_view(new.rules, new.x14, cell):
            errs.append(f"rules of {R.ref_text(*cell, *cell)} changed")
            if len(errs) > 5:
                return errs
    return errs


# ---------------------------------------------------------------- workbook

def sheet_parts(pkg):
    return [pkg.parts_ci[s.lower()] for s in R.sheets_of(pkg)]


def plan(path, exact_copies=True):
    pkg = P.Package(path)
    res = {"file": os.path.basename(path), "blockers": [], "sheets": {}, "flags": {"vba": False}}
    if pkg.is_xlsb():
        res["blockers"] = ["binaryWorkbook"]
        res["offered"] = False
        return res
    res["flags"]["vba"] = any(r[3] in R.RT_VBA for r in pkg.rels)
    dxfs = dxfs_of(pkg)
    for name in sheet_parts(pkg):
        s = Sheet(pkg.read(name), dxfs)
        if not s.rules:
            continue
        removed, kept = decide(s, pivot_priorities(pkg, name), exact_copies)
        res["sheets"][name] = {
            "rules": len(s.rules), "removed": [[r.priority, k.priority, how] for r, k, how in removed],
            "kept": [[r.priority, why] for r, why in kept],
            "sqref": {str(r.priority): sqref_text(r.rects) for r in s.rules if r.alive and r.changed},
            "brokenReferences": sum(any("#REF!" in f for f in r.formulas) for r in s.rules),
            "_new": edited_sheet(s)}
    res["offered"] = any(s["removed"] for s in res["sheets"].values())
    return res


def verify(path, p):
    pkg, errs = P.Package(path), []
    dxfs = dxfs_of(pkg)
    for name, sp in p["sheets"].items():
        errs += [f"{name}: {e}" for e in verify_sheet(Sheet(pkg.read(name), dxfs), Sheet(sp["_new"], dxfs))]
    return errs


def measure_book(job):
    key, path = job
    t0 = time.time()
    rec = {"key": key, "size": os.path.getsize(path), "status": "ok"}
    try:
        with open(path, "rb") as fh:
            if fh.read(4) != b"PK\x03\x04":
                return {**rec, "status": "skip:notZip"}
        pkg = P.Package(path)
        if pkg.is_xlsb():
            return {**rec, "status": "skip:xlsb"}
        dxfs = dxfs_of(pkg)
        a = {"sheets": 0, "sheetsBad": 0, "rules": 0, "x14": 0, "removed": {}, "kept": {}, "types": {}, "never": {}, "ref": 0,
             "samePriority": 0, "split": 0, "maxRanges": 0, "bytes": 0, "verifyErrors": 0, "maxRules": 0, "pivotRef": 0,
             "sheetsEdited": 0, "manyRules": 0}
        before, after = set(), set()
        for name in sheet_parts(pkg):
            pre, tail = b"", b""
            n = 0
            for c in R.entry_chunks(pkg, name):                # keep the root tag and the part after sheetData only
                if n < 1 << 16:
                    pre += c[:1 << 16]
                n += len(c)
                tail += c
                k = tail.rfind(b"sheetData")
                if k < 0:
                    tail = tail[-64:]
                else:
                    tail = tail[max(0, k - 32):]
            if b"cfRule" not in tail:
                continue
            m = [x for x in re.finditer(rb"</(?:[\w.\-]+:)?sheetData\s*>|<(?:[\w.\-]+:)?sheetData\s*/>", tail)]
            root = re.search(rb"<(?:[\w.\-]+:)?worksheet\b(?:[^>\"']|\"[^\"]*\"|'[^']*')*>", pre)
            a["sheets"] += 1
            try:
                light = root.group(0) + tail[m[-1].start():]
                s = Sheet(light, dxfs)
            except (ValueError, KeyError, AttributeError, IndexError, expat.ExpatError):
                a["sheetsBad"] += 1
                continue
            for r in s.rules:
                a["types"][r.type] = a["types"].get(r.type, 0) + 1
                if r.why:
                    a["never"][r.why] = a["never"].get(r.why, 0) + 1
                if "dxfId" in r.el.attrs:
                    before.add(r.el.attrs["dxfId"])
            ps = [r.priority for r in s.rules] + [x[0] for x in s.x14 if x[0] is not None]
            a["samePriority"] += len(ps) - len(set(ps))
            a["ref"] += sum(any("#REF!" in f for f in r.formulas) for r in s.rules)
            pp = pivot_priorities(pkg, name)
            a["pivotRef"] += len(pp)
            removed, kept = decide(s, pp)
            for r, _, how in removed:
                k = how + (":" + r.type if how == "exactCopy" else "")
                a["removed"][k] = a["removed"].get(k, 0) + 1
            for r, why in kept:
                k = why + (":" + r.type if why == "wholeRangeRule" else "")
                a["kept"][k] = a["kept"].get(k, 0) + 1
            after |= {r.el.attrs["dxfId"] for r in s.rules if r.alive and "dxfId" in r.el.attrs}
            a["rules"] += len(s.rules)
            a["maxRules"] = max(a["maxRules"], len(s.rules))
            a["x14"] += len(s.x14)
            if removed:
                new = edited_sheet(s)
                a["sheetsEdited"] += 1
                a["bytes"] += len(light) - len(new)
                a["maxRanges"] = max([a["maxRanges"]] + [len(r.rects) for r in s.rules if r.alive and r.changed])
                a["split"] += sum(len({sqref_text(r.rects) if r.changed else "" for r in b.rules if r.alive}) > 1
                                  for b in s.blocks)
                a["verifyErrors"] += len(verify_sheet(Sheet(light, dxfs), Sheet(new, dxfs), 1500))
        rec.update(a)
        rec["dxfFreed"] = len(before - after)
        rec["dxfUsed"] = len(before)
    except Exception as ex:  # noqa: BLE001 - measurement: every book gets a record
        rec["status"] = "error:" + type(ex).__name__
    rec["secs"] = round(time.time() - t0, 1)
    return rec


def measure(fn, manifest, out_path, workers=4):
    from multiprocessing import Pool
    base = os.path.dirname(os.path.abspath(manifest))
    done = {json.loads(line)["key"] for line in open(out_path)} if os.path.exists(out_path) else set()
    jobs = [(r["file"], os.path.join(base, r["file"])) for r in json.load(open(manifest)) if r["file"] not in done]
    jobs = sorted((j for j in jobs if os.path.exists(j[1])), key=lambda j: os.path.getsize(j[1]))
    with Pool(workers) as pool, open(out_path, "a") as out:
        for r in pool.imap_unordered(fn, jobs):
            out.write(json.dumps(r, ensure_ascii=False) + "\n")
            out.flush()


def summary(path):
    rs = [json.loads(line) for line in open(path)]
    s = {"books": len(rs), "status": {}}
    for r in rs:
        s["status"][r["status"]] = s["status"].get(r["status"], 0) + 1
        for k, v in r.items():
            if k in ("key", "status", "secs"):
                continue
            if isinstance(v, dict):
                d = s.setdefault(k, {})
                for kk, vv in v.items():
                    d[kk] = d.get(kk, 0) + vv
            elif k.startswith("max"):
                s[k] = max(s.get(k, 0), v)
            else:
                s[k] = s.get(k, 0) + v
    s["booksEdited"] = sum(1 for r in rs if r.get("removed"))
    s["booksRemoved10"] = sum(1 for r in rs if sum(r.get("removed", {}).values()) >= 10)
    s["maxSecs"] = max(r.get("secs", 0) for r in rs)
    return s


def main(argv):
    if len(argv) >= 3 and argv[0] == "measure":
        measure(measure_book, argv[1], argv[2], int(argv[3]) if len(argv) > 3 else 4)
    elif len(argv) >= 2 and argv[0] == "summary":
        print(json.dumps(summary(argv[1]), ensure_ascii=False, indent=1))
    elif len(argv) >= 2 and argv[0] == "plan":
        print(json.dumps(R.public_plan(plan(argv[1])), ensure_ascii=False, indent=1))
    else:
        print(__doc__, file=sys.stderr)
        return 64
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
