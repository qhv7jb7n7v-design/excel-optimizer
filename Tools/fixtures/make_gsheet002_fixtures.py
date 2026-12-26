#!/usr/bin/env python3
"""Generate fixtures for techcard GSHEET-002 (release 1.3) and their expected.json; check them against the reference.

Dev tool only, stdlib only. `name.xlsx` is the export as Google writes it, `name.after.xlsx` the copy the card asks for.
Expectations are written by hand from the card, not from the reference output.

  python3 -I Tools/fixtures/make_gsheet002_fixtures.py Tests/Fixtures/GSHEET-002          # write fixtures + expected
  python3 -I Tools/fixtures/make_gsheet002_fixtures.py check Tests/Fixtures/GSHEET-002    # books and reference vs expected
"""
import json
import os
import sys
import zipfile
from xml.etree import ElementTree
from xml.sax.saxutils import escape

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import make_formula_fixtures as G  # noqa: E402
import make_gsheet002_reference as R  # noqa: E402
import make_name001_fixtures as M  # noqa: E402
import make_range001_fixtures as B  # noqa: E402

BOOKS, EXP = {}, {}
DAMAGED, POLICIES = [], []
S, X = "_xlfn._xlws.SORT", "_xlfn."
L, P = "_xlfn.LAMBDA", "_xlpm."


def frozen(source, constant):
    return 'IFERROR(__xludf.DUMMYFUNCTION("' + source.replace('"', '""') + '"),' + constant + ")"


REST = '"COMPUTED_VALUE"'


SAID = {"emptyText": {"emptyText"}, "sort": {"textOrder", "blankIsZero"}, "sortOrder": {"textOrder", "blankIsZero"},
        "braces": {"blankIsZero"}, "blankCells": {"blankIsZero"}, "unique": {"letterCase", "blankIsZero"},
        "numbersInText": {"numbersInText"}, "formulaText": {"formulaLanguage"}}
CLOSING = {"sort", "sortOrder", "braces", "emptyText", "defaultArgument", "noEquivalent"}


def f(before, after, loss, *reasons, v="1", t="n", notices=(), kind="normal", ref=None, closes=None, array=False, wide=False):
    """A formula and what it becomes: another one, "value", "error", "unchanged" or "impossible".

    array: the copy has an array formula of the one cell; wide: the answer itself is an array.
    closes: Excel does not open the workbook with the old one; None: the reasons say it."""
    words = ("value", "error", "unchanged", "impossible")
    return {"f": before, "t": t, "v": v, "kind": kind, **({"ref": ref} if ref else {}),
            "result": after if after in words else "formula", "after": None if after in words else after,
            "loss": loss, "reasons": sorted(reasons), "notices": sorted(notices),
            "closes": bool(CLOSING & set(reasons)) if closes is None else closes, "array": array, "wide": wide,
            "consequences": sorted(set().union(*(SAID.get(r, set()) for r in reasons))) if after not in words else []}


def left(before, *notices, **more):
    return f(before, "unchanged", None, notices=notices, **more)


def one_cell(item, address, after):
    text, t, v = item["f"], item["t"], item["v"]
    result = item["result"] if after else "unchanged"
    if result == "formula":
        text = item["after"]
    if result in ("value", "error"):
        text = None
    if result == "error":
        t = "e"
    attrs = "" if item["kind"] == "normal" else f' t="{item["kind"]}"' + (f' ref="{item["ref"]}"' if "ref" in item else "") \
        + (' si="0"' if item["kind"] == "shared" else "")
    if after and item["array"]:
        attrs = f' t="array" ref="{address}"'
    body = "" if text is None else f"<f{attrs}>{escape(text)}</f>"
    body += "" if v is None else f"<v>{escape(v)}</v>"
    return f'<c r="{address}"' + (f' t="{t}"' if t != "n" else "") + f">{body}</c>"


def sheet(items, after):
    rows = [B.row(i, [one_cell(x, f"A{i}", after)] + ([] if x.get("more") is None else x["more"])) for i, x in enumerate(items, 1)]
    return B.sheet_xml(rows)


DATA = B.sheet_xml([B.row(i, [B.cell(f"A{i}", v=i), B.cell(f"B{i}", v=i % 3), B.cell(f"C{i}", v=10 - i)]) for i in range(1, 7)])


def fx(name, items, note, google=True, workbook=None, ext="xlsx", names="", tail=()):
    """workbook: why the formula alone does not tell it; the answers then are those of the whole book."""
    def parts(after):
        p = M.book([sheet(items, after), DATA, *tail], names=names, ext=ext)
        p["xl/workbook.xml"] = p["xl/workbook.xml"].replace('name="Sheet2"', 'name="Data"')
        return G.google(p) if google else p
    changed = any(x["result"] in ("formula", "value", "error") for x in items)
    BOOKS[f"{name}.{ext}"] = parts(False)
    if changed:
        BOOKS[f"{name}.after.{ext}"] = parts(True)
    EXP[f"{name}.{ext}"] = {"note": note, "cells": [{"cell": f"A{i}", **x} for i, x in enumerate(items, 1)],
                            **({"after": f"{name}.after.{ext}"} if changed else {}), **({"workbook": workbook} if workbook else {})}


def damaged(before, after, why):
    DAMAGED.append({"before": before, "after": after, "why": why})


def build():
    fx("pos_prefix_same", [
        f('MINIFS(Data!C2:C7,Data!B2:B7,"A")', X + 'MINIFS(Data!C2:C7,Data!B2:B7,"A")', "none", "prefix"),
        f("ROWS(SEQUENCE(3,2))", f"ROWS({X}SEQUENCE(3,2))", "none", "prefix"),
        f("MAXIFS(A1:A3,B1:B3,1)-MAXIFS(A1:A3,B1:B3,2)", f"{X}MAXIFS(A1:A3,B1:B3,1)-{X}MAXIFS(A1:A3,B1:B3,2)", "none", "prefix"),
        f('IFS(A1>1,"IFS(1)",TRUE,"")', X + 'IFS(A1>1,"IFS(1)",TRUE,"")', "none", "prefix", v="IFS(1)", t="str"),
        f("STDEV.S(A1:A3)+Data!A1", f"{X}STDEV.S(A1:A3)+Data!A1", "none", "prefix"),
        f("SUM(IFNA(A1,0), 1 )", f"SUM({X}IFNA(A1,0), 1 )", "none", "prefix"),
        f("Switch(A1,1,2)", X + "Switch(A1,1,2)", "none", "prefix"),
    ], "functions that need nothing but the prefix; a word in a string is none")
    fx("pos_prefix_shared", [f("IFS(B1>1,1,TRUE,0)", X + "IFS(B1>1,1,TRUE,0)", "none", "prefix", kind="shared", ref="A1:A3")],
       "the main formula of a shared group speaks for all of it")
    fx("pos_lambda_scopes", [
        f("BYROW(Data!C2:C7,LAMBDA(r,SUM(r)))", f"{X}BYROW(Data!C2:C7,{L}({P}r,SUM({P}r)))", "none", "prefix", closes=True),
        f("MAP(B1:B3,LAMBDA(r,REDUCE(0,B1:B3,LAMBDA(r,v,r+v))+r))",
          f"{X}MAP(B1:B3,{L}({P}r,{X}REDUCE(0,B1:B3,{L}({P}r,{P}v,{P}r+{P}v))+{P}r))", "none", "prefix", closes=True),
        f('LET(a,1,b,a+1,a&b&"a")', f'{X}LET({P}a,1,{P}b,{P}a+1,{P}a&{P}b&"a")', "none", "prefix", v='12a', t="str"),
        f("LAMBDA(a,a*3)(Data!C2)", f"{L}({P}a,{P}a*3)(Data!C2)", "none", "prefix"),
        f("LET(x,LET(x,2,x*x),x+1)", f"{X}LET({P}x,{X}LET({P}x,2,{P}x*{P}x),{P}x+1)", "none", "prefix"),
        f("LET(rate,2,Rate*tax)", f"{X}LET({P}rate,2,{P}Rate*tax)", "none", "prefix"),
        f("LAMBDA(a,a)(1)+a", f"{L}({P}a,{P}a)(1)+a", "none", "prefix"),
        f("SUM(LAMBDA( a , c , a+c )(1,2))", f"SUM({L}( {P}a , {P}c , {P}a+{P}c )(1,2))", "none", "prefix", closes=True),
        f("_xlfn.LAMBDA(a,a*2)(1)", f"{L}({P}a,{P}a*2)(1)", "none", "prefix", closes=True),
        f("LET(a,a,a)", f"{X}LET({P}a,a,{P}a)", "none", "prefix"),
    ], "every parameter and every mention of it where it is seen; a name outside is a name of the workbook")
    fx("pos_unique_caveat", [
        f("UNIQUE(Data!B2:B7)", X + "UNIQUE(Data!B2:B7)", "noticeable", "unique", kind="array", ref="A1:A3"),
        f('TEXTJOIN("; ",TRUE,Data!C1:C2)', X + 'TEXTJOIN("; ",TRUE,Data!C1:C2)', "noticeable", "numbersInText", t="str", v="10; 25.5"),
        f("FORMULATEXT(A1)", X + "FORMULATEXT(A1)", "noticeable", "formulaText", t="str", v="=UNIQUE(Data!B2:B7)"),
        f("SUM(VSTACK(A1:A2,B1:B2))", f"SUM({X}VSTACK(A1:A2,B1:B2))", "noticeable", "blankCells"),
        f("COUNTA(UNIQUE(CONCAT(A1,B1)))", f"COUNTA({X}UNIQUE({X}CONCAT(A1,B1)))", "noticeable", "unique", "numbersInText"),
    ], "a prefix is enough, and the answer may differ from that of Google")
    fx("pos_sort_forms", [
        f("SORT(Data!C1:C6)", S + "(Data!C1:C6)", "noticeable", "sort", kind="array", ref="A1:A6"),
        f("SUM(SORT(Data!A1:C6,3,TRUE))", f"SUM({S}(Data!A1:C6,3,TRUE))", "noticeable", "sort"),
        f("SUM(SORT(Data!A1:C6,3,FALSE))", f"SUM({S}(Data!A1:C6,3,-1))", "formula", "sort", "sortOrder"),
        f("SUM(SORT(Data!A1:C6,2,TRUE,3,FALSE))", f"SUM({S}(Data!A1:C6,{{2,3}},{{1,-1}}))", "formula", "sort", "sortOrder"),
        f("SUM(SORT(UNIQUE(Data!C1:C6)))", f"SUM({S}({X}UNIQUE(Data!C1:C6)))", "noticeable", "sort", "unique"),
        f("SUM(SORT(Data!A1:C6, 3, false))", f"SUM({S}(Data!A1:C6, 3, -1))", "formula", "sort", "sortOrder"),
        f("SUM(SORT(Data!A1:C6,3,0),SORT(Data!A1:C6,1,1))", f"SUM({S}(Data!A1:C6,3,-1),{S}(Data!A1:C6,1,1))", "formula", "sort", "sortOrder"),
        f("SUM(SORT(SORT(Data!A1:C6,3,FALSE),1,FALSE))", f"SUM({S}({S}(Data!A1:C6,3,-1),1,-1))", "formula", "sort", "sortOrder"),
    ], "TRUE stays as it is, FALSE becomes -1, several columns become two arrays")
    fx("pos_missing_argument", [
        f("ROUND(C2)", "ROUND(C2,0)", "none", "defaultArgument"),
        f("CEILING(2.5)+FLOOR(2.5)", "CEILING(2.5,1)+FLOOR(2.5,1)", "none", "defaultArgument"),
        f("IFERROR(1/0)", 'IFERROR(1/0,"")', "formula", "emptyText", t="str", v=""),
        f("ROUND(IFERROR(ROUNDUP(C2)))", 'ROUND(IFERROR(ROUNDUP(C2,0),""),0)', "formula", "defaultArgument", "emptyText"),
        f("ROUNDDOWN(MAXIFS(A1:A3,B1:B3,1) )", f"ROUNDDOWN({X}MAXIFS(A1:A3,B1:B3,1) ,0)", "none", "defaultArgument", "prefix"),
    ], "Excel does not open a workbook without these arguments")
    fx("pos_saved_value_instead", [
        f("INDEX(Data!C1:C6)", "value", "formula", "noEquivalent", v="10"),
        f("SUM(SORT(Data!A1:A6,Data!B1:B6,TRUE))", "value", "formula", "noEquivalent"),
        f("SUM(FILTER(Data!A1:A6,Data!B1:B6))", "value", "formula", "noEquivalent"),
        f("SUM(SORT(Data!A1:C6,3,-1))", "value", "formula", "noEquivalent"),
        f("SUM(SORT(Data!A1:C6,3))", "value", "formula", "noEquivalent"),
        f("LAMBDA(r,x1,r+x1)(1,2)", "value", "formula", "noEquivalent"),
        f("LAMBDA(r1c1,r1c1)(1)", "value", "formula", "noEquivalent"),
        f("LAMBDA(r,SUM(r:r))(1)", "value", "formula", "noEquivalent"),
        f("LET(x1,1,ROUND(x1))", "value", "formula", "noEquivalent"),
        f('INDEX(TEXT(A1,"yyyy"))', "value", "formula", "noEquivalent", t="str", v="1900"),
    ], "no formula for it, or none that is certain, and the workbook does not open as it is")
    fx("pos_braces", [
        f("SUM({Data!A2:A3;Data!A6:A7})", f"SUM({X}VSTACK(Data!A2:A3,Data!A6:A7))", "formula", "braces"),
        f("SUM({Data!A2:A3,Data!C2:C3})", f"SUM({X}HSTACK(Data!A2:A3,Data!C2:C3))", "formula", "braces"),
        f("SUM({A1:B1,C1;D1:D1,E1:F1})", f"SUM({X}VSTACK({X}HSTACK(A1:B1,C1),{X}HSTACK(D1:D1,E1:F1)))", "formula", "braces"),
        f("SUM({'It''s a sheet'!$A$1:$B$2; A1:B1})", f"SUM({X}VSTACK('It''s a sheet'!$A$1:$B$2, A1:B1))", "formula", "braces"),
        f("SUM({A1:B2;C1,D1})", f"SUM({X}VSTACK(A1:B2,{X}HSTACK(C1,D1)))", "formula", "braces"),
        f("SUM({A1:B2})", "SUM(A1:B2)", "formula", "braces"),
        f("SUM(SORT({A1:A2;B1:B2}))", f"SUM({S}({X}VSTACK(A1:A2,B1:B2)))", "formula", "braces", "sort"),
    ], "`;` puts one range under the other, `,` side by side")
    fx("pos_frozen_values", [
        f(frozen('QUERY(Data!A1:C6,"select A")', "25.5"), "value", "formula", "frozen", v="25.5"),
        f(frozen(REST, '"x & ""y"" <z>"'), "value", "none", "frozenRest", t="str", v='x & "y" <z>'),
        f(frozen(REST, "TRUE"), "value", "none", "frozenRest", t="b", v="1"),
        f(frozen(REST, '""'), "value", "none", "frozenRest", t="str", v=""),
        f(frozen(REST, "46027.0"), "value", "none", "frozenRest", v="46027"),
        f(frozen("JOIN(\";\",A1:A3)", '"1;2"'), "value", "formula", "frozen", t="str", v="1;2"),
        f(frozen(REST, "-1.5E-7"), "value", "none", "frozenRest", v="-0.00000015"),
    ], "the stand-in gives its constant in every Excel, and the constant is what the cell shows")
    fx("pos_frozen_errors", [
        f(frozen("FILTER(A1:A3,B1:B3>9)", '"#N/A"'), "error", "data", "frozen", "frozenError", t="str", v="#N/A"),
        f(frozen(REST, '"#REF!"'), "error", "data", "frozenRest", "frozenError", t="str", v="#REF!"),
        f(frozen("QUERY(A1)", '"#ERROR!"'), "value", "formula", "frozen", t="str", v="#ERROR!"),
    ], "an error saved as a text becomes an error, #ERROR! is a word of Google only")
    trace = [f(frozen("FLATTEN(B1:C2)", "1"), "value", "formula", "frozen"), f(frozen(REST, "2"), "value", "none", "frozenRest", v="2"),
             left(X + "UNIQUE(B1:B7)")]
    fx("pos_trace", trace, "an export another program has saved: only what is frozen", google=False)

    fx("pos_without_argument", [
        f("IFNA(1/0)", X + 'IFNA(1/0,"")', "formula", "emptyText", "prefix", t="e", v="#DIV/0!", closes=False),
        f("SUM(IFNA(XLOOKUP(9,B1:B3,C1:C3)))", f'SUM({X}IFNA({X}XLOOKUP(9,B1:B3,C1:C3),""))', "formula", "emptyText", "prefix", v="0",
          closes=False),
        f("NORM.S.DIST(0)", X + "NORM.S.DIST(0,TRUE)", "none", "defaultArgument", "prefix", v="0.5", closes=False),
        f("COUNTA(IFERROR(SORT(Data!A1:C6,3,FALSE)))", f'COUNTA(IFERROR({S}(Data!A1:C6,3,-1),""))', "formula", "emptyText", "sort",
          "sortOrder", v="18", array=True),
        f("COUNTA(IFERROR({Data!A1:A3;Data!B1:B3}))", f'COUNTA(IFERROR({X}VSTACK(Data!A1:A3,Data!B1:B3),""))', "formula", "emptyText",
          "braces", v="6", array=True),
        f("SUM(TAKE(Data!A1:A6,2))", f"SUM({X}TAKE(Data!A1:A6,2))", "noticeable", "blankCells", v="3"),
    ], "the empty text is told of whatever else the formula needs; IFNA and NORM.S.DIST do not keep the workbook closed")
    fx("pos_array_formula", [
        f("COUNTA(IFERROR(UNIQUE(Data!C1:C6),0))", f"COUNTA(IFERROR({X}UNIQUE(Data!C1:C6),0))", "noticeable", "unique", v="6", array=True),
        f("SUM(ROUND(SORT(Data!A1:A6,1,TRUE)))", f"SUM(ROUND({S}(Data!A1:A6,1,TRUE),0))", "noticeable", "sort", "defaultArgument",
          v="21", array=True),
        f("SUM(UNIQUE(Data!B1:B6)*2)", f"SUM({X}UNIQUE(Data!B1:B6)*2)", "noticeable", "unique", v="6", array=True),
        f("LET(n,UNIQUE(Data!B1:B6),SUM(n*2))", f"{X}LET({P}n,{X}UNIQUE(Data!B1:B6),SUM({P}n*2))", "noticeable", "prefix", "unique",
          v="6", array=True),
        f("SUM(IF(SEQUENCE(3)>1,1,0))", f"SUM(IF({X}SEQUENCE(3)>1,1,0))", "none", "prefix", v="2", array=True),
        f("SUMPRODUCT(ROUND(Data!A1:A6))", "SUMPRODUCT(ROUND(Data!A1:A6,0))", "none", "defaultArgument", v="21", array=True),
        f("SUM(TAKE(Data!A1:A6,2))+1", f"SUM({X}TAKE(Data!A1:A6,2))+1", "noticeable", "blankCells", v="4"),
        f("IFERROR(UNIQUE(Data!C1:C6),0)", f"IFERROR({X}UNIQUE(Data!C1:C6),0)", "noticeable", "unique", v="9"),
        f("MAX(MAP(Data!A1:A6,LAMBDA(v,v*2)))", f"MAX({X}MAP(Data!A1:A6,{L}({P}v,{P}v*2)))", "none", "prefix", v="12"),
        f("SUM(BYROW(Data!A1:C2,LAMBDA(r,SUM(r*2))))", f"SUM({X}BYROW(Data!A1:C2,{L}({P}r,SUM({P}r*2))))", "none", "prefix", v="46",
          array=True, closes=True),
        f("SUMPRODUCT(LET(n,UNIQUE(Data!B1:B6),n*2))", f"SUMPRODUCT({X}LET({P}n,{X}UNIQUE(Data!B1:B6),{P}n*2))", "noticeable", "prefix",
          "unique", v="6", array=True),
        f("UNIQUE(ABS(UNIQUE(Data!B1:B6)))", f"{X}UNIQUE(ABS({X}UNIQUE(Data!B1:B6)))", "noticeable", "unique", v="1", array=True, wide=True),
        f("TRANSPOSE(UNIQUE(Data!B1:B6))", f"TRANSPOSE({X}UNIQUE(Data!B1:B6))", "noticeable", "unique", v="1", array=True, wide=True),
        f("SUM(IFNA(UNIQUE(Data!B1:B6),0))", f"SUM({X}IFNA({X}UNIQUE(Data!B1:B6),0))", "noticeable", "prefix", "unique", v="3", array=True),
        f("SUM(LOOKUP(UNIQUE(Data!A1:A6),Data!A1:A6,Data!C1:C6))", f"SUM(LOOKUP({X}UNIQUE(Data!A1:A6),Data!A1:A6,Data!C1:C6))",
          "noticeable", "unique", v="39", array=True),
        f("SUM(SUMIF(Data!B1:B6,UNIQUE(Data!B1:B6),Data!A1:A6))", f"SUM(SUMIF(Data!B1:B6,{X}UNIQUE(Data!B1:B6),Data!A1:A6))",
          "noticeable", "unique", v="21", array=True),
        f("SUM(INDEX(Data!A1:A6,N(IF(1,MATCH(UNIQUE(Data!B1:B6),Data!B1:B6,0)))))",
          f"SUM(INDEX(Data!A1:A6,N(IF(1,MATCH({X}UNIQUE(Data!B1:B6),Data!B1:B6,0)))))", "noticeable", "unique", v="6", array=True),
        f("SUM(MAP(UNIQUE(Data!B1:B6),LAMBDA(v,XLOOKUP(v,Data!B1:B6,Data!A1:A6))))",
          f"SUM({X}MAP({X}UNIQUE(Data!B1:B6),{L}({P}v,{X}XLOOKUP({P}v,Data!B1:B6,Data!A1:A6))))", "noticeable", "prefix", "unique", v="6"),
        f("SUM(XMATCH(UNIQUE(Data!B1:B6),Data!B1:B6))", f"SUM({X}XMATCH({X}UNIQUE(Data!B1:B6),Data!B1:B6))",
          "noticeable", "prefix", "unique", v="6", array=True),
        f("SUM(IFNA(VLOOKUP(2,Data!A1:C6,{2,3},FALSE),0))", f"SUM({X}IFNA(VLOOKUP(2,Data!A1:C6,{{2,3}},FALSE),0))",
          "none", "prefix", v="10", array=True),
        f("SUM(HLOOKUP(1,Data!A1:C6,SEQUENCE(2),FALSE))", f"SUM(HLOOKUP(1,Data!A1:C6,{X}SEQUENCE(2),FALSE))", "none", "prefix",
          v="3", array=True),
        f("XLOOKUP(UNIQUE(Data!B1:B6),Data!B1:B6,Data!A1:A6)", f"{X}XLOOKUP({X}UNIQUE(Data!B1:B6),Data!B1:B6,Data!A1:A6)",
          "noticeable", "prefix", "unique", v="1"),
    ], "an ordinary formula would take the first item where one value is wanted; A7 to A9 lose nothing by it")
    fx("neg_array_unclear", [
        left("SUM(UNIQUE(Data!B1:B6)*Data!A1:A6)", "unreadable", v="21"),
        f("SUM(ROUND(SORT(Data!A1:A6,1,TRUE)*Data!B1:B6))", "value", "formula", "noEquivalent", v="21"),
        left("SUM(ABS(TRANSPOSE(Data!A1:A3)))", "unreadable", v="6"),
        left("SUMPRODUCT(IF(Data!A1:A6>3,1,0))", "unreadable", v="3"),
        left("SUMPRODUCT(ROUND(Data!A1:A6,0))", v="21"), left("SUMPRODUCT(LEN(Data!A1:A6)*(Data!B1:B6>0))", v="4"),
        left(f"ROWS({X}_xlws.FILTER(Data!A1:A6,Data!B1:B6>0))", v="4"), left("SUM(TRANSPOSE(Data!A1:C1))", "unreadable", v="11"),
        left("SUMPRODUCT(IFERROR(Data!A1:A6*2,0))", "unreadable", v="42"),
        left("INDEX(Data!A1:A6,MATCH(1,(Data!B1:B6=2)*(Data!C1:C6=5),0))", "unreadable", v="5"),
        left("SUM(ABS(UNIQUE(A1:A4)))", "unreadable", v="30", kind="shared", ref="A11"),
    ], "a range beside the array, a formula that needs no change, and a shared one, which cannot be an array formula")
    look = "Data!B1:B6,Data!A1:A6"
    many = f(f"IFNA(XLOOKUP(Data!B1:B2,{look}),0)", f"{X}IFNA({X}XLOOKUP(Data!B1:B2,{look}),0)", "none", "prefix", kind="array",
             ref="A12:B12", v="1")
    many["more"] = [B.cell("B12", v=2)]
    fx("neg_array_lookup", [
        left(f"SUM(XLOOKUP(UNIQUE(Data!B1:B6),{look}))", "unreadable", v="6"),
        left(f"SUM({X}XLOOKUP({{1;2;0}},{look})+0)", "unreadable", v="6"),
        left(f"SUM(XLOOKUP(Data!B1:B3,{look}))", "unreadable", v="6"),
        left("SUM(VLOOKUP(UNIQUE(Data!A1:A6),Data!A1:C6,3,FALSE))", "unreadable", v="39"),
        left("SUM(INDEX(Data!A1:A6,XMATCH(UNIQUE(Data!B1:B6),Data!B1:B6)))", "unreadable", v="6"),
        left(f"LET(x,XLOOKUP(UNIQUE(Data!B1:B6),{look}),SUM(x))", "unreadable", v="6"),
        f("SUM(VLOOKUP(SORT(Data!A1:A6,1,TRUE),Data!A1:C6,3,FALSE))", "value", "formula", "noEquivalent", v="39"),
        left("SUM(HLOOKUP(UNIQUE(Data!A1:C1,TRUE),Data!A1:C6,2,FALSE))", "unreadable", v="10"),
        left("SUM(INDEX(Data!A1:A6,SEQUENCE(3)))", "unreadable", v="6"),
        left("SUM(VLOOKUP(2,Data!A1:C6,{2,3},FALSE))", "unreadable", v="10"),
        left(f"COUNTA(IFERROR(XLOOKUP(UNIQUE(Data!B1:B6),{look}),0))", "unreadable", v="3", kind="array", ref="A11"),
        many,
    ], "Excel looks for the first value only, in an array formula too; an array as the answer of the cells stays as Google wrote it")
    whole = f("FILTER(Data!A1:A6,Data!B1:B6)", "value", "formula", "noEquivalent", kind="array", ref="A1:C1", v="1")
    whole["more"] = [B.cell("B1", v="2"), B.cell("C1", t="str", v="x")]
    fx("pos_whole_array", [whole], "every cell of the array has its value, so the formula may go")

    fx("neg_argument_count", [
        left("DAYS(A1)", "arguments", t="e", v="#N/A"), left("IFS(A1>1,1,2)", "arguments"), left("MINIFS(A1:A3,B1:B3)", "arguments"),
        left("XLOOKUP(1,B1:B3)", "arguments"), left("IFNA(A1,1,2)", "arguments"), left("XOR()", "arguments"),
        left("SUM(SEQUENCE(3),COVARIANCE.S(A1:A3))", "arguments"),
        f("ROUND(DAYS(A1))", "value", "formula", "noEquivalent"),
    ], "with the prefix Excel would not open the workbook, without it the cell shows an error as in Google")
    half, short = (f("FILTER(Data!A1:A6,Data!B1:B6)", "impossible", None, kind="array", ref=f"A{i}:B{i}", v="1") for i in (1, 2))
    half["more"] = [B.cell("B1", t="e", v="#N/A")]
    fx("neg_array_half", [half, short], "an array with an error, and one with a cell that is not there: no value to keep",
       workbook="the other cells")
    fx("neg_sort_computed", [
        f("SUM(SORT(Data!A1:C6,A1,TRUE))", "impossible", None, v="#N/A", t="e"),
        f("SUM(FILTER(A1:A3,B1:B3,C1:C3))", "impossible", None, v=None),
        f("INDEX(A1:B2)", "impossible", None, v="#REF!", t="e"),
    ], "no formula, and an error or nothing instead of a value: the workbook is not adapted at all")
    fx("neg_not_needed", [
        left("TRUNC(2.5)"), left("LOG(8)+ROUND(1,)"), left(X + "XLOOKUP(1,B1:B7,C1:C7)"), left(f"SUM({S}(B1:B4,1,-1))"),
        left("SUM({1,2;3,4})"), left('SUM({"a","#N/A";TRUE,-1.5E3})'), left("INDEX(B1:B4,2)"), left('IFERROR(1/0,"")'),
        left("my_function(1)"), left('"SORT(A1:A3)"'), left("round+sort"), left("Sort!A1+'UNIQUE(1)'!B1"),
    ], "Excel understands all of them, or nobody knows better")
    fx("neg_shown_only", [
        left('TEXT(A1,"yyyy-mm-dd")', "textFormat", t="str", v="2026-01-05"),
        left('TEXT(A1,"0.0%")', "textFormat", t="str", v="1.5%"), left('TEXT(A1,"0")', t="str", v="2"),
        left('TEXT(A1,"ГГГГ")', t="str", v="2026"),
        f('MINIFS(A1:A3,B1:B3,1)&TEXT(A1,"mmm")', X + 'MINIFS(A1:A3,B1:B3,1)&TEXT(A1,"mmm")', "none", "prefix",
          notices=["textFormat"], t="str", v="1Jan"),
        left('IMAGE("https://example.com/a.png")', "image", v=None), left("ISEMAIL(A1)", "googleFunction", t="b", v="0"),
        left('REGEXEXTRACT(A1,"a(b)")', "unknownFunction", t="str", v="b"),
    ], "what has no safe replacement is only shown; the rest of the same formula is still adapted")
    fx("neg_braces", [
        f("SUM({A1:A2,B1:B3})", "impossible", None, t="e", v="#REF!"),
        f("SUM({ROW(A1);A1})", "value", "formula", "noEquivalent"),
        f("SUM({A1;1})", "value", "formula", "noEquivalent"),
        f("SUM({A:A;B:B})", "value", "formula", "noEquivalent"),
    ], "the sizes differ, or something other than a range stands in the braces")
    fx("neg_lambda_names", [
        left("LAMBDA(x1,x1+1)(1)", "parameters"), left("LET(f,LAMBDA(x,x*2),f(3))", "parameters"),
        left("LAMBDA(a,SUM(a:a))(1)", "parameters"), left("MINIFS(A1:A3,B1:B3,1)+LAMBDA(ab12,ab12)(1)", "parameters"),
    ], "how Excel reads these parameters is not checked, and the workbook opens as it is: the whole formula stays")
    fx("neg_wrapper_shape", [
        left(frozen("QUERY(A1)", "2"), "unknownFrozen", v="3"),
        left(frozen("QUERY(A1)", "2"), "unknownFrozen", t="str", v="2"),
        left(frozen("QUERY(A1)", "2"), "unknownFrozen", v="2", kind="array", ref="A3"),
        left(frozen("QUERY(A1)", "2"), "unknownFrozen", v=None),
        left("SUM(" + frozen("QUERY(A1)", "2") + ",1)", "unknownFrozen", v="3"),
        left('"__xludf.DUMMYFUNCTION("', t="str", v="__xludf.DUMMYFUNCTION("),
        left('IFERROR(__xludf.DUMMYFUNCTION("QUERY(A1)"),1+1)', "unknownFrozen", v="2"),
    ], "the constant is not what the cell shows, or it is not exactly the form of Google")
    stays = "a name DUMMYFUNCTION, or a formula that asks whether the cell holds one"
    fx("neg_wrapper_named", [left(frozen("QUERY(A1)", "1"))], "the name of the workbook may give the function a meaning",
       names=M.dn("DUMMYFUNCTION", "Data!$A$1"), workbook=stays)
    fx("neg_wrapper_asked", [left(frozen("QUERY(A1)", "1")), f("ISFORMULA(A1)", X + "ISFORMULA(A1)", "none", "prefix", t="b", v="1"),
                             f(frozen("QUERY(A2)", "3"), "value", "formula", "frozen", v="3")],
       "A2 would answer FALSE", workbook=stays)
    fx("neg_wrapper_asked_by_name", [left(frozen("QUERY(A1)", "1"))], "GET.CELL answers with the formula of any cell",
       names=M.dn("asks", "GET.CELL(6,Data!$A$1)"), workbook=stays)
    fx("neg_not_google", [left("SORT(Data!C1:C6)"), left("UNIQUE(Data!B1:B6)"), left("ROUND(A1)")], "no sign of Google: not our workbook",
       google=False, workbook="the origin")

    # what L2 must not take for a replacement of the card
    damaged("SORT(A1:B3,2,FALSE)", S + "(A1:B3,2,1)", "the sign is wrong")
    damaged("SORT(A1:B3,2,FALSE)", S + "(A1:B3,2,FALSE)", "FALSE is left")
    damaged("SORT(A1:B3,2,TRUE)", S + "(A1:B3,2,-1)", "the sign is wrong")
    damaged("SORT(A1:B3,2,TRUE)", S + "(A1:B3,1,TRUE)", "another column")
    damaged("SORT(A1:B3,2,TRUE,1,FALSE)", S + "(A1:B3,{1,2},{1,-1})", "the columns are swapped")
    damaged("SORT(A1:B3,2,TRUE,1,FALSE)", S + "(A1:B3,{2,1},{-1,1})", "the signs are swapped")
    damaged("SORT(A1:B3)", X + "SORT(A1:B3)", "half of the prefix")
    damaged("{A1:A2;B1:B2}", X + "HSTACK(A1:A2,B1:B2)", "side by side instead of one under the other")
    damaged("{A1:A2;B1:B2}", X + "VSTACK(B1:B2,A1:A2)", "the order")
    damaged("{A1:A2;B1:B2}", X + "VSTACK(A1:A2,B1:B3)", "a longer range")
    damaged("{A1:A2;B1:B2}", X + "VSTACK(A1:A2)", "a range is lost")
    damaged("{A1:A2;B1:C2}", X + "VSTACK(A1:A2,B1:C2)", "the widths differ")
    damaged("{A1,B1;C1,D1}", f"{X}HSTACK({X}VSTACK(A1,B1),{X}VSTACK(C1,D1))", "turned by a right angle")
    damaged("LAMBDA(r,SUM(r))(1)", f"{L}({P}r,SUM(r))(1)", "a mention has no prefix")
    damaged("LAMBDA(r,SUM(r))(1)", f"{L}(r,SUM(r))(1)", "the parameter has no prefix")
    damaged("LAMBDA(r,r+a)(1)", f"{L}({P}r,{P}r+{P}a)(1)", "a name of the workbook became a parameter")
    damaged("LAMBDA(a,a)(1)+a", f"{L}({P}a,{P}a)(1)+{P}a", "outside of its LAMBDA")
    damaged("LET(a,a,a)", f"{X}LET({P}a,{P}a,{P}a)", "not seen in its own value")
    damaged("LAMBDA(x1,x1)(1)", f"{L}({P}x1,{P}x1)(1)", "a parameter that reads as a cell")
    damaged("ROUND(A1)", "ROUND(A1,1)", "another argument")
    damaged("CEILING(A1)", "CEILING(A1,0)", "another argument")
    damaged("IFERROR(A1)", "IFERROR(A1,0)", "another argument")
    damaged("IFNA(A1)", X + "IFNA(A1)", "Excel wants two arguments")
    damaged("IFNA(A1)", X + "IFNA(A1,0)", "another argument")
    damaged("NORM.S.DIST(A1)", X + "NORM.S.DIST(A1)", "Excel wants two arguments")
    damaged("NORM.S.DIST(A1)", X + "NORM.S.DIST(A1,FALSE)", "another argument")
    damaged("DAYS(A1)", X + "DAYS(A1)", "Excel wants two arguments")
    damaged("IFS(A1,1,2)", X + "IFS(A1,1,2)", "no pairs")
    damaged("MINIFS(A1:A3,B1:B3)", X + "MINIFS(A1:A3,B1:B3)", "no pairs")
    damaged("UNICODE(A1,1)", X + "UNICODE(A1,1)", "one argument too many")
    damaged("XOR()", X + "XOR()", "no argument")
    damaged("ROUND(A1)", "ROUND(A1)", "left as it is, and the workbook does not open")
    damaged("ROUND(A1,2)", "ROUND(A1,0)", "nothing was missing")
    damaged("MINIFS(A1:A3,B1:B3,1)", X + "MAXIFS(A1:A3,B1:B3,1)", "another function")
    damaged("MINIFS(A1:A3,B1:B3,1)", X + "MINIFS(A1:A4,B1:B3,1)", "another range")
    damaged('CONCAT(A1,"a")', X + 'CONCAT(A1,"b")', "another text")
    damaged("SUM(UNIQUE(A1:A3))", "SUM(UNIQUE(A1:A3))+0", "something is added")
    damaged("MINIFS(A1:A3,B1:B3,1)", X + "MINIFS(A1:A3,B1:B3,1)+1", "something is added")
    damaged("my_function(1)", X + "my_function(1)", "a prefix for a function nobody knows")
    damaged("A1 B1", "A1B1", "the blank is an operator")
    damaged("SUM(FILTER(A1:A3,B1:B3))", f"SUM({X}_xlws.FILTER(A1:A3,B1:B3))", "the third argument of FILTER means something else")

    # the answers to the questions of the card, other than the working ones
    policy = lambda which, item: POLICIES.append({"policy": which, **item})
    policy("frozenKept", left(frozen("QUERY(A1)", "1"), "frozenKept"))
    policy("frozenKept", left(frozen(REST, "1"), "frozenKept"))
    policy("differingByValue", f("SUM(SORT(A1:A3))", "value", "formula", "byPolicy", closes=True))
    policy("differingByValue", f("UNIQUE(A1:A3)", "value", "formula", "byPolicy"))
    policy("differingByValue", f("SUM(SORT(A1:A3))", f"SUM({S}(A1:A3))", "noticeable", "sort", t="e", v="#N/A"))
    policy("differingByValue", f("MINIFS(A1:A3,B1:B3,1)", X + "MINIFS(A1:A3,B1:B3,1)", "none", "prefix"))
    policy("textByValue", f('TEXT(A1,"yyyy")', "value", "formula", "byPolicy", t="str", v="2026"))
    policy("textByValue", left('TEXT(A1,"0")', t="str", v="1"))


def write_all(folder):
    os.makedirs(folder, exist_ok=True)
    for name, parts in BOOKS.items():
        B.write(folder, name, parts)
    with open(os.path.join(folder, "expected.json"), "w") as out:
        json.dump({"books": EXP, "damaged": DAMAGED, "policies": POLICIES}, out, ensure_ascii=False, indent=1, sort_keys=True)
        out.write("\n")
    print(f"{len(BOOKS)} books -> {folder}")


def cells(path):
    q = "{%s}" % B.NS_T
    root = ElementTree.fromstring(zipfile.ZipFile(path).read("xl/worksheets/sheet1.xml"))
    alone = {"t": "array"}
    return {c.get("r"): (c.get("t", "n"), c.findtext(q + "v"), c.findtext(q + "f"),
                         any(f.attrib == {**alone, "ref": c.get("r")} for f in c.iter(q + "f"))) for c in root.iter(q + "c")}


def check(folder):
    want = json.load(open(os.path.join(folder, "expected.json")))
    bad = total = 0
    names = set()
    for name, e in sorted(want["books"].items()):
        errs, before = [], cells(os.path.join(folder, name))
        after = cells(os.path.join(folder, e["after"])) if "after" in e else before
        names |= {name, e.get("after", name)}
        for c in e["cells"]:
            text, (t, v) = c["f"], (c["t"], c["v"])
            if before[c["cell"]] [:3] != (t, v, text):
                errs.append(f"{c['cell']}: the book has {before[c['cell']]}")
            result = {"formula": (t, v, c["after"]), "value": (t, v, None), "error": ("e", v, None)}.get(c["result"], (t, v, text))
            if after[c["cell"]][:3] != result or c["array"] and not after[c["cell"]][3]:
                errs.append(f"{c['cell']}: the copy has {after[c['cell']]}")
            if "workbook" not in e:
                errs += compared(c)
        bad, total = bad + bool(errs), total + 1
        print(("ok   " if not errs else "FAIL ") + name + "".join("\n  " + x for x in errs))
    files = {n for n in os.listdir(folder) if n.endswith((".xlsx", ".xlsm"))}
    if files != names:
        bad += 1
        print("FAIL files without an expectation, or the other way round:", sorted(files ^ names))
    for d in want["damaged"]:    # the reference never proposes any of them
        total += 1
        if R.answer(d["before"], "n", "1")["after"] == d["after"]:
            bad += 1
            print("FAIL the reference proposes", d["after"])
    print(f"{total - bad}/{total}")
    return bool(bad)


def compared(c):
    got = R.answer(c["f"], c["t"], c["v"], c["kind"] != "normal", c["kind"] == "shared")
    return [f"{c['f']}: {k}: {v} instead of {c[k]}" for k, v in got.items() if v != c[k]]


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "check":
        sys.exit(check(sys.argv[2]))
    if len(sys.argv) != 2 or sys.argv[1].startswith("-") or sys.argv[1] == "check":
        sys.exit(__doc__)
    build()
    write_all(sys.argv[1])
