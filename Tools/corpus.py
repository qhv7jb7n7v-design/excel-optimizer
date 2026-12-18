#!/usr/bin/env python3
"""Corpus runner and gate sets of Excel Optimizer (design docs/design/1.8-testing.md, sections 2, 3.3, 4).

Run as `python3 -I Tools/corpus.py <command> ...` (stdlib only, no third-party packages).

  gate      build the gate set `gate-0.1` (25 private + 25 public books) -> corpus/gates.json
  run       analyze every book with the real `xlopt` process, check the invariants, write corpus/runs/<run>/
  diff      compare a run with the accepted snapshot, by meaning (section 3.3)
  accept    make a run the accepted snapshot corpus/snapshots/current/

The corpora live outside the repository (`corpus/` next to the repository folder, see corpus/README.md). The private
one is confidential: nothing this tool prints or writes into summary.md names a sheet or quotes a value. Private
books are named `cNNN` only; counts, codes and numbers are all that is shown.
"""

import argparse
import datetime
import hashlib
import json
import os
import re
import resource
import shutil
import signal
import subprocess
import sys
import tempfile
import time

TOOLS = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(TOOLS)
PROJECT = os.path.dirname(os.path.dirname(REPO))  # …/01 Excel Optimizer
CORPUS = os.path.join(PROJECT, "corpus")
CORPORA = ("private", "public")
GATE = "gate-0.1"


# MARK: manifests and files


def sha256_of(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def load_manifest(corpus_dir, corpus):
    """The manifest rows of one corpus by file (path inside the corpus folder), with `sha256` filled in."""
    with open(os.path.join(corpus_dir, corpus, "manifest.json"), encoding="utf-8") as handle:
        rows = json.load(handle)
    result = {}
    for row in rows:
        row = dict(row)
        row["sha256"] = row.get("sha256") or row.get("sha")
        result[row["file"]] = row
    return result


def atomic_write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    temporary = path + ".tmp"
    with open(temporary, "w", encoding="utf-8") as handle:
        handle.write(data)
    os.replace(temporary, path)


# MARK: gate (T1)

# Design 1.8 section 2.2: (corpus, file, features). Features are what the book is in the set for. The ones the manifest
# can tell (CHECKABLE) are verified against it: a wrong tag is a warning, not a silent claim.
GATE_SET = [
    ("private", "c028.xlsx", ["heavy", "huge-sheet"]),
    ("private", "c029.xlsx", ["heavy", "pivot", "external-links", "images"]),
    ("private", "c031.xlsm", ["heavy", "vba"]),
    ("private", "c033.xlsx", ["slowest-analysis"]),
    ("private", "c001.xlsx", ["names-1000"]),
    ("private", "c003.xlsm", ["names-1000", "vba"]),
    ("private", "c004.xlsx", ["excel-for-mac"]),
    ("private", "c007.xlsx", ["foreign-writer", "pivot"]),
    ("private", "c013.xlsx", ["charts"]),
    ("private", "c014.xlsx", ["comments"]),
    ("private", "c017.xlsx", ["connections"]),
    ("private", "c021.xlsx", ["data-descriptor"]),
    ("private", "c023.xlsx", ["external-links"]),
    ("private", "c043.xlsx", ["images"]),
    ("private", "c048.xlsx", ["many-cellxfs"]),
    ("private", "c051.xlsx", ["pivot"]),
    ("private", "c056.xlsx", ["slicers"]),
    ("private", "c059.xlsx", ["small"]),
    ("private", "c062.xlsm", ["vba"]),
    ("private", "c068.xls", ["legacy-xls"]),
    ("private", "c071.xlsb", ["xlsb", "pivot"]),
    ("private", "c074.xlsb", ["xlsb", "vba"]),
    ("private", "c079.xlsx", ["sheet-background"]),
    ("private", "c082.xlsx", ["oversized-resolution"]),
    ("private", "c083.xlsb", ["xlsb", "images"]),
    ("public", "poi/SimpleStrict.xlsx", ["strict"]),
    ("public", "calamine/strict_iso_paths.xlsx", ["strict"]),
    ("public", "calamine/password_protected.xlsx", ["encrypted"]),
    ("public", "poi/poifs/protected_sha512.xlsx", ["encrypted"]),
    ("public", "calamine/zip_local_header_mismatch.xlsx", ["broken-archive"]),
    ("public", "poi/duplicate-filename.xlsx", ["broken-archive"]),
    ("public", "lo/xlsx/forcepoint107.xlsx", ["broken-archive"]),
    ("public", "poi/clusterfuzz-testcase-minimized-POIXSSFFuzzer-5937385319563264.xlsx", ["broken-archive"]),
    ("public", "poi/poc-xmlbomb.xlsx", ["xml-bomb"]),
    ("public", "poi/poc-shared-strings.xlsx", ["xml-bomb"]),
    ("public", "lo/xlsx/tdf82984_zip64XLSXImport.xlsx", ["zip64"]),
    ("public", "poi/Simple.xlsb", ["xlsb"]),
    ("public", "calamine/macro_sheets.xlsb", ["xlsb", "macro-sheet"]),
    ("public", "calamine/vba.xlsm", ["vba"]),
    ("public", "poi/xmldsign/hello-world-signed.xlsx", ["signed"]),
    ("public", "poi/test.xltx", ["template"]),
    ("public", "poi/xssf-enum.xltx.xlsx", ["extension-mismatch"]),
    ("public", "closedxml/Other/GoogleSheets/file1.xlsx", ["google-sheets"]),
    ("public", "lo/xlsx/universal-content.xlsx", ["libreoffice"]),
    ("public", "calamine/pivots.xlsx", ["pivot"]),
    ("public", "poi/64759.xlsx", ["threaded-comments"]),
    ("public", "calamine/picture_richdata.xlsx", ["cell-picture"]),
    ("public", "poi/58325_db.xlsx", ["ole", "largest-public"]),
    ("public", "calamine/too_small.xls", ["not-a-table"]),
    ("public", "calamine/cfb_difat_oom.xls", ["broken-cfb"]),
]

# feature -> test on a manifest row. Rows of non-ZIP books lack some keys, hence `get`. «zip64» is not checkable: the
# manifest marks the zip64 end-of-central-directory record, while the small LibreOffice book of the set only declares
# version 45 in its headers (design 1.8, 2.2: it is there for the version, not for the record).
def _count(key):
    return lambda row: (row.get(key) or 0) > 0


CHECKABLE = {
    "vba": _count("vba"),
    "pivot": _count("pivot"),
    "images": _count("media"),
    "charts": _count("charts"),
    "comments": _count("comments"),
    "connections": _count("conns"),
    "signed": _count("sig"),
    "slicers": _count("slicers"),
    "strict": lambda row: bool(row.get("strict")),
    "data-descriptor": lambda row: bool(row.get("dd")),
    "xlsb": lambda row: row["file"].lower().endswith(".xlsb"),
    "legacy-xls": lambda row: row["file"].lower().endswith(".xls"),
    "template": lambda row: row["file"].lower().endswith(".xltx"),
}


def gate_command(args):
    manifests = {corpus: load_manifest(args.corpus_dir, corpus) for corpus in CORPORA}
    entries, warnings = [], []
    for corpus, file, features in GATE_SET:
        row = manifests[corpus].get(file)
        if row is None:
            sys.exit(f"gate: {corpus}/{file} is not in the manifest")
        path = os.path.join(args.corpus_dir, corpus, file)
        if not os.path.isfile(path):
            sys.exit(f"gate: {corpus}/{file} is not on disk")
        digest = sha256_of(path)
        if digest != row["sha256"]:
            sys.exit(f"gate: {corpus}/{file}: SHA-256 differs from the manifest")
        for feature in features:
            test = CHECKABLE.get(feature)
            if test is not None and not test(row):
                warnings.append(f"{corpus}/{file}: the manifest does not show «{feature}»")
        entries.append({"corpus": corpus, "file": file, "sha256": digest, "covers": features})

    counts = {corpus: sum(1 for e in entries if e["corpus"] == corpus) for corpus in CORPORA}
    if len(entries) != 50 or counts != {"private": 25, "public": 25} or len({(e["corpus"], e["file"]) for e in entries}) != 50:
        sys.exit(f"gate: the set must be 25 + 25 different books, got {counts}")

    path = os.path.join(args.corpus_dir, "gates.json")
    gates = {}
    if os.path.exists(path):
        with open(path, encoding="utf-8") as handle:
            gates = json.load(handle)
    gates[GATE] = entries
    atomic_write(path, json.dumps(gates, ensure_ascii=False, indent=1, sort_keys=True) + "\n")

    coverage = {}
    for entry in entries:
        for feature in entry["covers"]:
            coverage.setdefault(feature, []).append(entry["corpus"])
    print(f"{GATE}: {len(entries)} books ({counts['private']} private + {counts['public']} public) -> {path}")
    print("feature                  books  private  public")
    for feature in sorted(coverage):
        owners = coverage[feature]
        print(f"{feature:<24} {len(owners):>5}  {owners.count('private'):>7}  {owners.count('public'):>6}")
    checkable = [f for f in coverage if f in CHECKABLE]
    print(f"{len(coverage)} features, every one covered; {len(checkable)} of them verified against the manifests")
    for warning in warnings:
        print("warning:", warning)
    return 1 if warnings else 0


# MARK: command line


def build_parser():
    parser = argparse.ArgumentParser(prog="corpus.py", description=__doc__.split("\n\n")[0])
    parser.add_argument("--corpus-dir", default=CORPUS, help="folder with private/ public/ gates.json (default: corpus/)")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("gate", help=f"build the gate set {GATE} (25 + 25) in gates.json").set_defaults(run=gate_command)
    return parser


def main(argv):
    args = build_parser().parse_args(argv)
    return args.run(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
