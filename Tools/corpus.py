#!/usr/bin/env python3
"""Corpus runner and gate sets of Excel Optimizer (design docs/design/1.8-testing.md, sections 2, 3.3, 4).

Run as `python3 -I Tools/corpus.py <command> ...` (stdlib only, no third-party packages).

  gate      build the gate set `gate-0.1` (25 private + 25 public books) -> corpus/gates.json
  run       analyze every book with the real `xlopt` process, check the invariants, write corpus/runs/<run>/
  diff      compare a run with the accepted snapshot, by meaning (section 3.3)
  accept    make a run the accepted snapshot corpus/snapshots/current/
  bench     median time and peak RSS of xlopt analyze on big books
  weightcheck  the A-01 weight map against the ZIP records and `zipinfo -l` on ten books (section 5)
  optimize  PKG-003, META-001, PKG-001 with every confirmation; L1 and the saving (design 2.2, T13)
  roundtrip xlopt optimize (every LOW and MEDIUM) on every book, the copy compared with the source part by part
            and by `analyze`, a second dry run of the copy (task 2.9, Q-02; task 2.8, V-01/V-02)
  noop      Execution with an empty plan (NoopCorpusTests): the copy equals the source part by part, raw (V-01)
  gate02    build the set `gate-0.2` (100 writable books) from the rows of a full roundtrip run
  anonymize xlopt anonymize on every book: refusals by reason, L1 and audit, growth of the compressed size, A-3
            (design 2.6, T10); numbers and XML names only, with the leak check of `run`
  check04   release 0.4 on every book: `optimize` with its list of what was removed, `validate`, the reference part by
            part, the estimate, a second run, time and memory against an older build (design 4.2, T22)
  gate04    build the set `gate-0.4` (200 books) from the rows of `check04 --offers`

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


# MARK: run (T2)

TIMEOUT = 120  # seconds per process (design 1.8, section 4)
REJECTING = {"encrypted", "legacy_xls", "not_spreadsheet", "corrupted", "unsupported"}  # F-01 verdicts that end in exit 2
RUNS = (("json", ["--format", "json"], ".json"), ("ru", ["--format", "md", "--lang", "ru"], ".ru.md"),
        ("en", ["--format", "md", "--lang", "en"], ".en.md"))

# Books whose exit code differs from the F-01 reference for a known reason: SHA-256 of the file -> reason. A new
# difference is looked into, not added without a reason (same rule as `allowed` of AnalyzerCorpusTests).
KNOWN_EXIT = {
    "d8d18753dead72c625d6369fb10d15aa820a7d69f453d811da9e3afb43f43708":
        "Preflight rejects a data-descriptor bit without a descriptor (D-3)",
}


def git_commit():
    def git(*arguments):
        return subprocess.run(["git", "-C", REPO, *arguments], capture_output=True, text=True).stdout.strip()

    commit = git("rev-parse", "--short", "HEAD") or "nogit"
    return commit + ("+" if git("status", "--porcelain", "--", "Sources", "Package.swift") else "")


def spawn(argv, stdout_path, timeout):
    """Runs one process; returns exit code, signal, seconds, peak RSS (bytes) and whether it timed out. A fresh
    wait4 per child gives its own rusage, which /usr/bin/time -l would give too, without parsing its text."""
    import threading

    with open(stdout_path, "wb") as out, tempfile.TemporaryFile() as err:
        started = time.perf_counter()
        process = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=out, stderr=err)
        expired = []

        def expire():
            expired.append(True)
            process.kill()

        timer = threading.Timer(timeout, expire)
        timer.start()
        _, status, usage = os.wait4(process.pid, 0)
        timer.cancel()
        process.returncode = 0
        seconds = time.perf_counter() - started
        err.seek(0)
        errors = err.read(4096).decode("utf-8", "replace")
    code = os.waitstatus_to_exitcode(status)
    return {"exit": code if code >= 0 else None, "signal": -code if code < 0 else None, "seconds": round(seconds, 3),
            "rss": usage.ru_maxrss, "timeout": bool(expired), "stderr": len(errors)}


def f01_expectations(corpus_dir, targets, scratch):
    """F-01 reference verdicts, by position: the detector answers in the order of its arguments."""
    if not targets:
        return []
    paths = [os.path.join(corpus_dir, corpus, file) for corpus, file in targets]
    answer = subprocess.run([sys.executable, "-I", os.path.join(TOOLS, "fixtures", "f01_reference_detector.py"), *paths],
                            capture_output=True, text=True)
    lines = [json.loads(line) for line in answer.stdout.splitlines() if line.strip()]
    if answer.returncode != 0 or len(lines) != len(paths):
        sys.exit("run: the F-01 reference did not answer every book")
    with open(os.path.join(scratch, "f01.jsonl"), "w", encoding="utf-8") as handle:
        for line in lines:
            handle.write(json.dumps(line, ensure_ascii=False) + "\n")
    return [line["verdict"] for line in lines]


def string_keys():
    """Every key of the report catalogs: a key in a Markdown report is a text that was not found."""
    with open(os.path.join(REPO, "Sources", "XLReport", "Generated", "Strings.swift"), encoding="utf-8") as handle:
        return set(re.findall(r'^\s+"([A-Za-z0-9_.\-]+)": \.', handle.read(), re.M)), handle.name


WORD = re.compile(r"[^\W_]{4,}")


def words(text):
    return {word for word in WORD.findall(text.lower()) if not word.isdigit()}


def check_book(entry, corpus_dir, binary, report_dir, keep_markdown, key_file, timeout, keys):
    """One book: fingerprint, three `xlopt analyze` processes, fingerprint again. Returns the result row and the
    words of the Markdown reports (for the leak check)."""
    corpus, file = entry["corpus"], entry["file"]
    path = os.path.join(corpus_dir, corpus, file)
    folder = os.path.dirname(path)

    def fingerprint():
        status = os.stat(path)
        return {"sha256": sha256_of(path), "mtime_ns": status.st_mtime_ns, "size": status.st_size,
                "folder": sorted(os.listdir(folder))}

    before = fingerprint()
    problems, runs, texts = [], {}, ""
    if entry.get("sha256") and before["sha256"] != entry["sha256"]:
        problems.append("sha256-differs-from-manifest")
    for name, options, suffix in RUNS:
        target = os.path.join(report_dir, corpus, file + suffix)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        argv = [binary, "analyze", path, *options]
        if name == "json":
            argv += ["--corpus", "--key-file", key_file]
        result = spawn(argv, target, timeout)
        runs[name] = result
        if result["timeout"]:
            problems.append(f"timeout-{name}")
        elif result["signal"] is not None:
            problems.append(f"signal-{result['signal']}-{name}")
        elif result["exit"] not in (0, 2, 3):
            problems.append(f"exit-{result['exit']}-{name}")
        elif result["exit"] == 3:
            problems.append(f"module-failed-{name}")
        size = os.path.getsize(target)
        result["bytes"] = size
        if name != "json" and result["exit"] in (0, 3):
            with open(target, encoding="utf-8", errors="replace") as handle:
                text = handle.read()
            texts += text
            if size == 0:
                problems.append(f"empty-{name}")
            if any(key in text for key in keys):
                problems.append(f"unresolved-text-key-{name}")
        if name != "json" and not (keep_markdown or result["exit"] not in (0, 3)):
            os.remove(target)
    after = fingerprint()
    if after["sha256"] != before["sha256"]:
        problems.append("source-changed")
    if after["mtime_ns"] != before["mtime_ns"] or after["size"] != before["size"]:
        problems.append("source-touched")
    if after["folder"] != before["folder"]:
        problems.append("folder-changed")
    codes = {run["exit"] for run in runs.values() if run["exit"] is not None}
    if len(codes) > 1:
        problems.append("exit-codes-differ")

    # what the report says: verdict, module statuses and the finding codes, numbers only
    summary = None
    if runs["json"]["exit"] in (0, 3):
        try:
            with open(os.path.join(report_dir, corpus, file + ".json"), encoding="utf-8") as handle:
                report = json.load(handle)
            summary = {"verdict": report["summary"]["verdict"], "modules": report["summary"]["modules"],
                       "findings": report["summary"]["findings"]}
            if report["export"]["profile"] != "corpus":
                problems.append("report-profile-not-corpus")
        except (ValueError, KeyError, OSError):
            problems.append("report-is-not-json")
    row = {"corpus": corpus, "file": file, "gate": bool(entry.get("gate")), "size": before["size"],
           "exit": runs["json"]["exit"], "runs": runs, "report": summary, "problems": problems,
           "known": KNOWN_EXIT.get(before["sha256"])}
    return row, words(texts)


def select(args, manifests):
    """The books of this run, in the order of the manifests: corpus, file, manifest SHA-256, gate flag."""
    gate = {}
    if args.gate:
        with open(os.path.join(args.corpus_dir, "gates.json"), encoding="utf-8") as handle:
            sets = json.load(handle)
        if args.gate not in sets:
            sys.exit(f"run: gates.json has no set {args.gate}")
        gate = {(row["corpus"], row["file"]): row["sha256"] for row in sets[args.gate]}
    corpora = [name for name in args.corpora.split(",") if name]
    entries = []
    for corpus in corpora:
        if corpus not in CORPORA:
            sys.exit(f"run: unknown corpus {corpus}")
        for file in sorted(manifests[corpus]):
            row = manifests[corpus][file]
            in_gate = (corpus, file) in gate
            if args.only_gate and not in_gate:
                continue
            if args.files and not any(part in file for part in args.files):
                continue
            entries.append({"corpus": corpus, "file": file, "gate": in_gate,
                            "sha256": gate.get((corpus, file), row["sha256"])})
    for key in gate:  # the set must still be on disk and complete
        if key[0] in corpora and not any((e["corpus"], e["file"]) == key for e in entries) and not args.files:
            sys.exit(f"run: {key[0]}/{key[1]} of {args.gate} is not in the manifest")
    return entries


def run_swift(args, run_dir, scratch, metrics_files):
    """The three Swift corpus suites: ZIP+XML (XLPackageTests), Preflight+F-01 (XLCoreTests), analyzers."""
    environment = dict(os.environ)
    environment["XLOPT_CORPUS_PRIVATE"] = os.path.join(args.corpus_dir, "private")
    environment["XLOPT_CORPUS_PUBLIC"] = os.path.join(args.corpus_dir, "public")
    environment["XLOPT_F01_REFERENCE"] = os.path.join(scratch, "f01-all.jsonl")
    environment["XLOPT_ANALYZER_REFERENCE"] = metrics_files
    results = []
    for name, filter_ in (("corpus-tests", "CorpusTests"), ("analyzer-corpus", "AnalyzerCorpus")):
        started = time.perf_counter()
        log = os.path.join(run_dir, f"swift-{name}.log")
        with open(log, "wb") as handle:
            code = subprocess.run([os.path.join(TOOLS, "test.sh"), "--filter", filter_], cwd=REPO, env=environment,
                                  stdout=handle, stderr=subprocess.STDOUT).returncode
        with open(log, encoding="utf-8", errors="replace") as handle:
            text = handle.read()
        totals = re.findall(r"Test run with (\d+) tests? in (\d+) suites? (passed|failed)", text)
        results.append({"suite": name, "filter": filter_, "exit": code, "seconds": round(time.perf_counter() - started, 1),
                        "tests": sum(int(t[0]) for t in totals), "failed_runs": sum(1 for t in totals if t[2] == "failed")})
    return results


def reference_files(args, entries, scratch):
    """Reference jsonl files for the Swift suites, over the whole folders as the README does."""
    f01 = os.path.join(scratch, "f01-all.jsonl")
    metrics = os.path.join(scratch, "metrics.jsonl")
    with open(f01, "w", encoding="utf-8") as out:
        for corpus in CORPORA:
            folder = os.path.join(args.corpus_dir, corpus)
            found = sorted(os.path.join(root, name) for root, _, names in os.walk(folder) for name in names
                           if os.path.splitext(name)[1].lower() not in {".json", ".md", ".png", ".mpl", ""}
                           and not name.startswith("."))
            if found:
                out.write(subprocess.run([sys.executable, "-I", os.path.join(TOOLS, "fixtures", "f01_reference_detector.py"),
                                          *found], capture_output=True, text=True).stdout)
    with open(metrics, "w", encoding="utf-8") as out:
        for corpus in CORPORA:
            out.write(subprocess.run([sys.executable, "-I", os.path.join(TOOLS, "fixtures", "corpus_metrics.py"),
                                      os.path.join(args.corpus_dir, corpus)], capture_output=True, text=True).stdout)
    return metrics


def megabytes(value):
    return f"{value / (1 << 20):.0f}"


def summarize(run, rows, leak, snapshot_note):
    """summary.md: criterion | required | actual | status, for the gate set and for the whole corpus."""

    def name(row):
        return row["file"] if row["corpus"] == "public" else os.path.splitext(row["file"])[0]

    def table(subset):
        count = len(subset)
        slow = max((max(r["seconds"] for r in row["runs"].values()) for row in subset), default=0)
        peak = max((max(r["rss"] for r in row["runs"].values()) for row in subset), default=0)

        def bad(prefix):
            return [row for row in subset if any(p.startswith(prefix) for p in row["problems"])]

        crashes = [row for row in subset if any(p.startswith(("signal", "timeout", "exit-")) for p in row["problems"])]
        failed = bad("module-failed")
        changed = [row for row in subset if any(p in ("source-changed", "source-touched", "folder-changed")
                                                for p in row["problems"])]
        verdicts = [row for row in subset if any(p in ("exit-differs-from-F-01", "sha256-differs-from-manifest")
                                                 for p in row["problems"])]
        texts = [row for row in subset if any(p.startswith(("empty-", "unresolved-text-key", "report-")) for p in row["problems"])]
        lines = ["| Критерий | Требуется | Факт | Статус |", "| --- | --- | --- | --- |"]

        def line(criterion, required, actual, ok):
            lines.append(f"| {criterion} | {required} | {actual} | {'✅' if ok else '❌'} |")

        line("Книг обработано", "все", count, count > 0)
        line("Падения (сигнал, код 70, тайм-аут)", "0", len(crashes), not crashes)
        line("Модуль `failed` (код 3)", "0", len(failed), not failed)
        line("Исходник не изменён (SHA-256, mtime, папка)", "0 изменений", len(changed), not changed)
        line("Код выхода = вердикт F-01 и SHA-256 = манифест", "0 расхождений", len(verdicts), not verdicts)
        line("Отчёты: JSON разбирается, MD RU/EN не пусты, без ключей текста", "0 нарушений", len(texts), not texts)
        line("Самый долгий процесс", f"≤ {run['timeout']} с", f"{slow:.2f} с", slow < run["timeout"])
        line("Пик RSS", "информативно", f"{megabytes(peak)} МБ", True)
        return lines, crashes + failed + changed + verdicts + texts

    gate_rows = [row for row in rows if row["gate"]]
    out = [f"# Прогон корпуса {run['name']}", "",
           f"Коммит `{run['commit']}`, xlopt `{run['xlopt']}`, {run['started']}, длительность {run['minutes']:.1f} мин.",
           f"Итог: **{'ВОРОТА ПРОЙДЕНЫ ПО ПРОГОНУ' if run['ok'] else 'ЕСТЬ ПРОВАЛЫ'}**", ""]
    if gate_rows:
        lines, _ = table(gate_rows)
        out += [f"## Набор {run['gate']} ({len(gate_rows)} книг)", "", *lines, ""]
    lines, _ = table(rows)
    out += [f"## Весь прогон ({len(rows)} книг)", "", *lines, ""]

    codes = {}
    for row in rows:
        for run_name in ("json", "ru", "en"):
            result = row["runs"][run_name]
            key = "тайм-аут" if result["timeout"] else f"сигнал {result['signal']}" if result["signal"] else str(result["exit"])
            codes[(run_name, key)] = codes.get((run_name, key), 0) + 1
    out += ["## Коды выхода (процессов)", "", "| Код | json | ru | en |", "| --- | --- | --- | --- |"]
    for key in sorted({key for _, key in codes}):
        out.append(f"| {key} | " + " | ".join(str(codes.get((n, key), 0)) for n in ("json", "ru", "en")) + " |")
    out.append("")

    def top(title, measure, unit):
        ranked = sorted(rows, key=lambda row: -max(measure(r) for r in row["runs"].values()))[:5]
        return [f"**{title}:** " + ", ".join(f"{name(row)} — {max(measure(r) for r in row['runs'].values()):{unit}}"
                                             for row in ranked), ""]

    out += ["## Время и память", ""]
    out += top("5 самых долгих, с", lambda r: r["seconds"], ".2f")
    out += top("5 с наибольшим пиком RSS, МБ", lambda r: r["rss"] / (1 << 20), ".0f")

    failures = [(row, row["problems"]) for row in rows if row["problems"] and not row["known"]]
    known = [row for row in rows if row["problems"] and row["known"]]
    out += ["## Провалы", ""]
    if failures:
        out += [f"- {name(row)}: {', '.join(problems)}" for row, problems in failures]
    else:
        out.append("Нет.")
    if known:
        out += ["", "Известные расхождения (причина записана в `KNOWN_EXIT`):", ""]
        out += [f"- {name(row)}: {row['known']}" for row in known]
    out.append("")

    out += ["## Swift-наборы", "", "| Набор | Фильтр | Код | Тестов | Секунд |", "| --- | --- | --- | --- | --- |"]
    for suite in run["swift"]:
        out.append(f"| {suite['suite']} | {suite['filter']} | {suite['exit']} | {suite['tests']} | {suite['seconds']} |")
    if not run["swift"]:
        out.append("| не запускались | | | | |")
    out += ["", "## Снимок", "", snapshot_note, "", "## Утечки", "", leak, ""]
    return "\n".join(out)


def leaked_words(vocabulary, private_manifest, text, own=frozenset()):
    """Words of the private books' reports that a text must not contain: not a word of a public report, not a word
    of the report catalogs, not a book name. Only the number of them is ever printed."""
    allowed = vocabulary["public"] | words(open(string_keys()[1], encoding="utf-8").read())
    allowed |= {os.path.splitext(file)[0].lower() for file in private_manifest} | {"xlsx", "xlsm", "xlsb"} | set(own)
    return (vocabulary["private"] - allowed) & words(text)


def run_command(args):
    started_at = time.perf_counter()
    manifests = {corpus: load_manifest(args.corpus_dir, corpus) for corpus in CORPORA}
    entries = select(args, manifests)
    if not entries:
        sys.exit("run: no books selected")
    key_file = os.path.join(args.corpus_dir, "private", ".redaction-key")
    if not os.path.isfile(key_file):
        sys.exit(f"run: no key file {key_file}. Create it once: head -c 32 /dev/urandom > <path>; chmod 600 <path>")

    binary = args.xlopt
    if not binary:
        if not args.no_build:
            build = subprocess.run(["swift", "build", "-c", "release", "--product", "xlopt"], cwd=REPO,
                                   capture_output=True, text=True)
            if build.returncode != 0:
                sys.exit("run: `swift build -c release --product xlopt` failed:\n" + build.stderr[-2000:])
        binary = os.path.join(REPO, ".build", "release", "xlopt")
    if not os.access(binary, os.X_OK):
        sys.exit(f"run: {binary} is not executable")
    version = subprocess.run([binary, "--version"], capture_output=True, text=True).stdout.strip().removeprefix("xlopt ") or "?"

    today = datetime.date.today().isoformat()
    name = args.name or f"{today}_{git_commit()}"
    run_dir = os.path.join(args.corpus_dir, "runs", name)
    suffix = 1
    while os.path.exists(run_dir):
        suffix += 1
        run_dir = os.path.join(args.corpus_dir, "runs", f"{name}_{suffix}")
    os.makedirs(os.path.join(run_dir, "reports"))
    name = os.path.basename(run_dir)
    print(f"run {name}: {len(entries)} books, xlopt {version}", flush=True)

    keys, _ = string_keys()
    scratch = tempfile.mkdtemp(prefix="xlopt-corpus-")
    rows, vocabulary = [], {"private": set(), "public": set()}
    try:
        expectations = [] if args.skip_reference else f01_expectations(
            args.corpus_dir, [(e["corpus"], e["file"]) for e in entries], scratch)
        for index, entry in enumerate(entries):
            row, found = check_book(entry, args.corpus_dir, binary, os.path.join(run_dir, "reports"),
                                    bool(entry["gate"]), key_file, args.timeout, keys)
            vocabulary[entry["corpus"]] |= found
            if expectations:
                should_reject = expectations[index] in REJECTING
                if row["exit"] in (0, 2, 3) and (row["exit"] == 2) != should_reject and not row["known"]:
                    row["problems"].append("exit-differs-from-F-01")
                row["f01"] = expectations[index]
            rows.append(row)
            if row["problems"] and not row["known"]:
                print(f"  FAIL {entry['corpus']}/{entry['file'] if entry['corpus'] == 'public' else os.path.splitext(entry['file'])[0]}: "
                      f"{', '.join(row['problems'])}", flush=True)
            elif (index + 1) % 50 == 0:
                print(f"  {index + 1}/{len(entries)}", flush=True)

        swift = []
        if not args.skip_swift:
            print("Swift corpus suites…", flush=True)
            swift = run_swift(args, run_dir, scratch, reference_files(args, entries, scratch))
    finally:
        shutil.rmtree(scratch, ignore_errors=True)

    with open(os.path.join(run_dir, "results.jsonl"), "w", encoding="utf-8") as handle:
        for row in rows:
            handle.write(json.dumps(row, ensure_ascii=False, sort_keys=True) + "\n")

    failed = [row for row in rows if row["problems"] and not row["known"]]
    swift_failed = [suite for suite in swift if suite["exit"] != 0]
    note = snapshot_note(args, run_dir)
    run = {"name": name, "commit": git_commit(), "xlopt": version, "gate": args.gate, "swift": swift,
           "started": datetime.datetime.now().strftime("%Y-%m-%d %H:%M"), "timeout": args.timeout,
           "minutes": (time.perf_counter() - started_at) / 60, "ok": not failed and not swift_failed}

    # leak check: no word of a private book's Markdown that is not a template word may stand in summary.md
    # `own` are the words of this tool's own text: the template of summary.md, the run and the public book names
    own = words(summarize(dict(run, swift=[{"suite": "-", "filter": "-", "exit": 0, "tests": 0, "seconds": 0}]), [],
                          note, "")) | words(name) | words(" ".join(manifests["public"]))
    text = summarize(run, rows, "", note)
    leaked = leaked_words(vocabulary, manifests["private"], text, own)
    run["ok"] = run["ok"] and not leaked
    text = summarize(run, rows, f"Слов приватных книг в этом файле: {len(leaked)}." + (" ❌" if leaked else ""), note)
    atomic_write(os.path.join(run_dir, "summary.md"), text)
    atomic_write(os.path.join(run_dir, "run.json"), json.dumps(
        {key: run[key] for key in ("name", "commit", "xlopt", "gate", "started", "ok")} | {"books": len(rows)},
        indent=1, sort_keys=True) + "\n")
    print(f"{'OK' if run['ok'] else 'FAILED'}: {len(rows)} books, {len(failed)} failures, "
          f"{len(swift_failed)} Swift suites failed, {run['minutes']:.1f} min -> {run_dir}")
    return 0 if run["ok"] else 1


# MARK: diff and accept (T5)

SNAPSHOT = "snapshots/current"
STYLE_KEYS = ("numFmts", "fonts", "fills", "borders", "cellStyleXfs", "cellXfs", "dxfs", "cellStylesBuiltIn",
              "cellStylesCustom", "tableStylesCustom")
NAME_KEYS = ("total", "local", "hidden", "textContainsRefError")


def numbers_of(module, report):
    """The key numbers of a module, those of corpus_metrics.py: a path -> an integer. Strings are never taken."""
    result = {}

    def number(path, value):
        if isinstance(value, (int, float)) and not isinstance(value, bool):
            result[path] = value

    def count(path, items):
        if isinstance(items, list):
            result[path] = len(items)

    if module == "A-01":
        number("fileSize", report.get("fileSize"))
        for category in report.get("categories", []):
            number(f"footprint.{category.get('category')}", category.get("footprint"))
            number(f"partCount.{category.get('category')}", category.get("partCount"))
    elif module == "A-02":
        sheets = report.get("sheets") or []
        result["sheets"] = len(sheets)
        for state in ("hidden", "veryHidden"):
            result[state] = sum(1 for sheet in sheets if sheet.get("state") == state)
        result["tables"] = sum(len(sheet.get("tables") or []) for sheet in sheets)
        result["pivotTables"] = sum(len(sheet.get("pivotTables") or []) for sheet in sheets)
        count("pivotCaches", report.get("pivotCaches"))
        count("externalLinks", report.get("externalLinks"))
        number("connections", report.get("connectionCount"))
        for key in ("slicerCount", "timelineCount"):
            result[key] = sum(sheet.get(key) or 0 for sheet in sheets if isinstance(sheet.get(key), int))
        for key in STYLE_KEYS:
            number(f"styles.{key}", (report.get("styles") or {}).get(key))
        for key in NAME_KEYS:
            number(f"names.{key}", (report.get("definedNames") or {}).get(key))
    elif module == "A-03":
        count("images", report.get("images"))
        count("duplicateGroups", report.get("duplicateGroups"))
        count("externalImages", report.get("externalImages"))
    return result


def flatten(value, path="", out=None):
    """Every scalar of a JSON value under its path (list items by position). Only the paths are ever printed."""
    out = {} if out is None else out
    if isinstance(value, dict):
        for key in value:
            flatten(value[key], f"{path}.{key}" if path else key, out)
    elif isinstance(value, list):
        for index, item in enumerate(value):
            flatten(item, f"{path}[{index}]", out)
    else:
        out[path] = value
    return out


def meaning(report):
    """What a report says, for the comparison by meaning (design 1.8, 3.3)."""
    modules = report.get("modules", [])
    codes, bodies = {}, {}
    for module in modules:
        for finding in module.get("findings", []):
            codes[finding.get("code")] = codes.get(finding.get("code"), 0) + 1
            body = json.dumps(finding, sort_keys=True)
            bodies[body] = bodies.get(body, 0) + 1
    for finding in report.get("findings", []):
        codes[finding.get("code")] = codes.get(finding.get("code"), 0) + 1
        body = json.dumps(finding, sort_keys=True)
        bodies[body] = bodies.get(body, 0) + 1
    return {"verdict": (report.get("summary") or {}).get("verdict"),
            "format": (report.get("format") or {}).get("verdict"),
            "status": {m.get("module"): m.get("status") for m in modules},
            "codes": codes, "bodies": bodies,
            "numbers": {m.get("module"): numbers_of(m.get("module"), m.get("report") or {}) for m in modules},
            "flat": {m.get("module"): flatten(m.get("report") or {}) for m in modules},
            "format_flat": flatten({k: v for k, v in (report.get("format") or {}).items()})}


def describe_difference(old, new):
    """One line for one book: what changed, in words of codes and numbers; empty when nothing did."""
    parts = []
    if old["verdict"] != new["verdict"] or old["format"] != new["format"]:
        parts.append(f"verdict {old['verdict']}/{old['format']} → {new['verdict']}/{new['format']}")
    for module in sorted(set(old["status"]) | set(new["status"])):
        if old["status"].get(module) != new["status"].get(module):
            parts.append(f"{module} status {old['status'].get(module)} → {new['status'].get(module)}")
    gone = {c: old["codes"][c] - new["codes"].get(c, 0) for c in old["codes"] if old["codes"][c] > new["codes"].get(c, 0)}
    came = {c: new["codes"][c] - old["codes"].get(c, 0) for c in new["codes"] if new["codes"][c] > old["codes"].get(c, 0)}
    if gone or came:
        parts.append("codes " + " ".join([f"+{c}×{n}" for c, n in sorted(came.items())]
                                         + [f"−{c}×{n}" for c, n in sorted(gone.items())]))
    elif old["bodies"] != new["bodies"]:
        changed = sum(abs(old["bodies"].get(b, 0) - new["bodies"].get(b, 0)) for b in set(old["bodies"]) | set(new["bodies"])) // 2
        parts.append(f"{changed} findings with other arguments or order")
    for module in sorted(set(old["numbers"]) | set(new["numbers"])):
        before, after = old["numbers"].get(module, {}), new["numbers"].get(module, {})
        moved = [f"{key} {before.get(key)}→{after.get(key)}" for key in sorted(set(before) | set(after))
                 if before.get(key) != after.get(key)]
        if moved:
            parts.append(f"{module} " + ", ".join(moved))
    for module in sorted(set(old["flat"]) | set(new["flat"])):
        before, after = old["flat"].get(module, {}), new["flat"].get(module, {})
        differing = sum(1 for key in set(before) | set(after) if before.get(key) != after.get(key))
        key_numbers = sum(1 for key in set(old["numbers"].get(module, {})) | set(new["numbers"].get(module, {}))
                          if old["numbers"].get(module, {}).get(key) != new["numbers"].get(module, {}).get(key))
        if differing and not key_numbers:
            parts.append(f"{module}: {differing} fields changed")
    before, after = old["format_flat"], new["format_flat"]
    differing = sum(1 for key in set(before) | set(after) if before.get(key) != after.get(key))
    if differing and old["format"] == new["format"]:
        parts.append(f"format: {differing} fields changed")
    return "; ".join(parts)


def book_name(corpus, file):
    return file if corpus == "public" else os.path.splitext(file)[0]


def load_results(folder):
    rows = {}
    path = os.path.join(folder, "results.jsonl")
    if os.path.exists(path):
        with open(path, encoding="utf-8") as handle:
            for line in handle:
                row = json.loads(line)
                rows[(row["corpus"], row["file"])] = row
    return rows


def resolve_run(args, name):
    for candidate in (name, os.path.join(args.corpus_dir, "runs", name)):
        if os.path.isdir(os.path.join(candidate, "reports")):
            return os.path.abspath(candidate)
    sys.exit(f"no run {name}: expected a folder with reports/ (a name under {os.path.join(args.corpus_dir, 'runs')} or a path)")


def compare_runs(run_dir, snapshot_dir):
    """The differences between a run and a snapshot: lines by book, timing marks, books on one side only."""
    new_rows, old_rows = load_results(run_dir), load_results(snapshot_dir)
    lines, marks, compared = [], [], 0
    for key in sorted(set(new_rows) | set(old_rows)):
        corpus, file = key
        label = book_name(corpus, file)
        if key not in old_rows:
            lines.append(f"{label}: new book, not in the snapshot")
            continue
        if key not in new_rows:
            lines.append(f"{label}: in the snapshot, not in the run")
            continue
        reports = []
        for folder in (snapshot_dir, run_dir):
            path = os.path.join(folder, "reports", corpus, file + ".json")
            try:
                with open(path, encoding="utf-8") as handle:
                    reports.append(meaning(json.load(handle)))
            except (OSError, ValueError):
                reports.append(None)
        if reports[0] is None or reports[1] is None:
            if reports[0] is not reports[1]:
                lines.append(f"{label}: a report is missing or not JSON on one side")
            continue
        compared += 1
        text = describe_difference(*reports)
        if text:
            lines.append(f"{label}: {text}")
        slow_old = max(r["seconds"] for r in old_rows[key]["runs"].values())
        slow_new = max(r["seconds"] for r in new_rows[key]["runs"].values())
        if slow_new > slow_old * 1.1 and slow_new - slow_old > 0.2:
            marks.append(f"{label}: time {slow_old:.2f} → {slow_new:.2f} s")
        rss_old = max(r["rss"] for r in old_rows[key]["runs"].values())
        rss_new = max(r["rss"] for r in new_rows[key]["runs"].values())
        if rss_new > rss_old * 1.1 and rss_new - rss_old > (16 << 20):
            marks.append(f"{label}: peak RSS {megabytes(rss_old)} → {megabytes(rss_new)} MB")
    return {"lines": lines, "marks": marks, "compared": compared}


def snapshot_note(args, run_dir):
    snapshot = os.path.join(args.corpus_dir, SNAPSHOT)
    if not os.path.isdir(snapshot):
        return "Снимка нет: сначала `corpus.py accept <прогон>`."
    result = compare_runs(run_dir, snapshot)
    out = [f"Сравнение со снимком `{SNAPSHOT}`: сверено {result['compared']} отчётов, "
           f"отличается {len(result['lines'])}, пометок скорости и памяти {len(result['marks'])} (информативно)."]
    out += [f"- {line}" for line in result["lines"][:30]]
    if len(result["lines"]) > 30:
        out.append(f"- … и ещё {len(result['lines']) - 30}")
    out += [f"- {line}" for line in result["marks"][:10]]
    return "\n".join(out)


def diff_command(args):
    run_dir = resolve_run(args, args.run)
    snapshot = os.path.abspath(args.snapshot) if args.snapshot else os.path.join(args.corpus_dir, SNAPSHOT)
    if not os.path.isdir(snapshot):
        sys.exit(f"diff: no snapshot {snapshot}; accept a run first")
    result = compare_runs(run_dir, snapshot)
    for line in result["lines"]:
        print(line)
    for line in result["marks"]:
        print("mark:", line)
    print(f"{result['compared']} reports compared, {len(result['lines'])} differ, {len(result['marks'])} speed or memory marks")
    return 1 if result["lines"] else 0


def accept_command(args):
    run_dir = resolve_run(args, args.run)
    meta_path = os.path.join(run_dir, "run.json")
    if os.path.exists(meta_path):
        with open(meta_path, encoding="utf-8") as handle:
            meta = json.load(handle)
        if not meta.get("ok") and not args.force:
            sys.exit("accept: this run has failures (see summary.md); fix them or accept it with --force")
    elif not args.force:
        sys.exit("accept: the run has no run.json; --force to accept it anyway")
    current = os.path.join(args.corpus_dir, SNAPSHOT)
    if os.path.isdir(current):
        result = compare_runs(run_dir, current)
        for line in result["lines"][:50]:
            print(line)
        print(f"against the current snapshot: {result['compared']} reports compared, {len(result['lines'])} differ")
    staging = current + ".new"
    shutil.rmtree(staging, ignore_errors=True)
    os.makedirs(staging)
    shutil.copytree(os.path.join(run_dir, "reports"), os.path.join(staging, "reports"),
                    ignore=shutil.ignore_patterns("*.md"))
    for name in ("results.jsonl", "run.json", "summary.md"):
        if os.path.exists(os.path.join(run_dir, name)):
            shutil.copy2(os.path.join(run_dir, name), staging)
    if os.path.isdir(current):
        older = os.path.join(args.corpus_dir, "snapshots", "previous")
        shutil.rmtree(older, ignore_errors=True)
        os.replace(current, older)
    os.replace(staging, current)
    print(f"snapshot {SNAPSHOT} is now the run {os.path.basename(run_dir)} ({args.corpus_dir})")
    return 0



# MARK: bench (T6)

BASELINE = "runs/baseline.json"


def bench_command(args):
    """`xlopt analyze` over big books, several times each: the median time and peak RSS, into runs/baseline.json
    (information for 0.1: the blocking threshold of -10 % regression starts with 1.0, NFT-9)."""
    import statistics

    binary = args.xlopt or os.path.join(REPO, ".build", "release", "xlopt")
    if not os.access(binary, os.X_OK):
        sys.exit(f"bench: {binary} is not executable; run `swift build -c release --product xlopt`")
    path = os.path.join(args.corpus_dir, BASELINE)
    baseline = {}
    if os.path.exists(path):
        with open(path, encoding="utf-8") as handle:
            baseline = json.load(handle)
    scratch = tempfile.mkdtemp(prefix="xlopt-bench-")
    failed = False
    try:
        for file in args.files:
            name = os.path.basename(file)
            for kind, options in (("md", ["--format", "md", "--lang", "en"]),):
                results = [spawn([binary, "analyze", file, *options], os.path.join(scratch, "out"), args.timeout)
                           for _ in range(args.repeat)]
                bad = [r for r in results if r["timeout"] or r["exit"] != 0]
                seconds = statistics.median(r["seconds"] for r in results)
                rss = statistics.median(r["rss"] for r in results)
                entry = {"bytes": os.path.getsize(file), "median_seconds": round(seconds, 2), "median_rss_mb": round(rss / (1 << 20)),
                         "runs": args.repeat, "seconds": [r["seconds"] for r in results], "xlopt": args.label or "",
                         "bad_runs": len(bad)}
                baseline[f"{name}:{kind}"] = entry
                within = seconds <= 60 and rss <= (1536 << 20) and not bad
                failed = failed or not within
                print(f"{name} ({entry['bytes'] >> 20} MB): median {seconds:.2f} s, peak RSS {rss / (1 << 20):.0f} MB, "
                      f"times {entry['seconds']}, bad runs {len(bad)} — {'within' if within else 'OVER'} 60 s / 1.5 GB")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    atomic_write(path, json.dumps(baseline, indent=1, sort_keys=True) + "\n")
    return 1 if failed else 0


# MARK: weightcheck (T7)

# Design 1.8, section 5: an independent check of the A-01 weight map. The bytes are counted here from the ZIP records
# themselves (own walk of the central directory, cross-checked with `zipfile` and the system `zipinfo -l`), the parts
# are sorted into categories by path only (WEIGHT_PATHS), and both are compared with `xlopt analyze --format json`.
# A-01 sorts by relationship type, not by path, so a path category may differ: such parts are counted and printed as
# «moved by relationship», which explains the difference of the category sums. Bytes of a part never differ.

# (corpus, file, why). Ten books of gate-0.1 that differ in what drives the weight (design 1.8, section 5; T7 brief).
WEIGHT_SET = [
    ("private", "c029.xlsx", "61 sheets, 100 pivot tables, pictures, external links"),
    ("private", "c028.xlsx", "largest private book (79 MB), one huge sheet"),
    ("private", "c031.xlsm", "macros, 600+ external links, heavy sheets"),
    ("private", "c071.xlsb", "binary workbook with pivot tables"),
    ("private", "c043.xlsx", "63 pictures and 184 embedded objects"),
    ("private", "c007.xlsx", "third-party writer (openpyxl), pivot cache"),
    ("private", "c059.xlsx", "small book, 10 parts"),
    ("public", "poi/SimpleStrict.xlsx", "Strict OOXML"),
    ("public", "poi/58325_db.xlsx", "embedded OLE objects, largest public book"),
    ("public", "lo/xlsx/tdf82984_zip64XLSXImport.xlsx", "LibreOffice writer, ZIP version 45"),
]

# Path rules, first match wins: (prefix of the lower-case path without the leading slash, category). Deliberately
# simple — it is the second opinion, not a copy of the A-01 relationship table.
WEIGHT_PATHS = [
    ("xl/worksheets/", "sheets"), ("xl/chartsheets/", "sheets"), ("xl/dialogsheets/", "sheets"),
    ("xl/macrosheets/", "sheets"), ("xl/namedsheetviews/", "sheets"),
    ("xl/sharedstrings.", "sharedStrings"), ("xl/styles.", "styles"), ("xl/theme/", "styles"),
    ("xl/calcchain.", "calcChain"), ("xl/media/", "media"),
    ("xl/drawings/", "drawings"), ("xl/charts/", "drawings"), ("xl/diagrams/", "drawings"),
    ("xl/comments", "comments"), ("xl/threadedcomments/", "comments"), ("xl/persons/", "comments"),
    ("xl/tables/", "tables"), ("xl/querytables/", "tables"),
    ("xl/pivottables/", "pivot"), ("xl/pivotcache/", "pivot"), ("xl/slicers/", "pivot"),
    ("xl/slicercaches/", "pivot"), ("xl/timelines/", "pivot"), ("xl/timelinecaches/", "pivot"),
    ("xl/externallinks/", "externalLinks"), ("xl/vbaproject", "vba"),
    ("xl/embeddings/", "embeddings"), ("xl/activex/", "embeddings"), ("xl/ctrlprops/", "embeddings"),
    ("customxml/", "customXml"), ("xl/model/", "dataModel"), ("docprops/", "metadata"),
    ("xl/printersettings/", "printerSettings"), ("_xmlsignatures/", "signatures"),
    ("xl/workbook.", "workbook"), ("xl/connections.", "workbook"), ("xl/metadata.", "workbook"),
    ("xl/volatiledependencies.", "workbook"), ("xl/revisions/", "workbook"), ("xl/xmlmaps.", "workbook"),
    ("xl/richdata/", "workbook"), ("xl/webextensions/", "workbook"), ("xl/usernames.", "workbook"),
]


def path_category(name):
    lower = name.lstrip("/").lower()
    if lower == "[content_types].xml" or lower.endswith(".rels"):
        return "packageStructure"
    for prefix, category in WEIGHT_PATHS:
        if lower.startswith(prefix):
            return category
    return "unknown"


def _u16(data, at):
    return int.from_bytes(data[at:at + 2], "little")


def _u32(data, at):
    return int.from_bytes(data[at:at + 4], "little")


def _u64(data, at):
    return int.from_bytes(data[at:at + 8], "little")


def zip_bytes(path):
    """Footprint of every ZIP entry (local header + data + data descriptor + central record) and of the archive
    records, from the file's own bytes. Returns {"size", "entries": [(name, footprint, compressed)], "records", "gaps",
    "zipfile": problems of the cross-check with the stdlib reader}."""
    import zipfile

    size = os.path.getsize(path)
    with open(path, "rb") as handle:
        data = handle.read()
    eocd = data.rfind(b"PK\x05\x06", max(0, size - 65557))
    if eocd < 0:
        raise ValueError("no end of central directory record")
    records = [(eocd, 22 + _u16(data, eocd + 20))]
    count, cd_size, cd_offset = _u16(data, eocd + 10), _u32(data, eocd + 12), _u32(data, eocd + 16)
    locator = eocd - 20
    if locator >= 0 and data[locator:locator + 4] == b"PK\x06\x07":
        records.append((locator, 20))
        zip64 = _u64(data, locator + 8)
        if data[zip64:zip64 + 4] == b"PK\x06\x06":
            records.append((zip64, 12 + _u64(data, zip64 + 4)))
            count, cd_size, cd_offset = _u64(data, zip64 + 32), _u64(data, zip64 + 40), _u64(data, zip64 + 48)

    with zipfile.ZipFile(path) as archive:
        infos = archive.infolist()
    problems = []
    if len(infos) != count:
        problems.append(f"zipfile lists {len(infos)} entries, the end record says {count}")
    entries, spans, at = [], [], cd_offset
    for index in range(count):
        if data[at:at + 4] != b"PK\x01\x02":
            raise ValueError(f"central record {index} has no signature")
        flags, name_length, extra_length, comment_length = (_u16(data, at + 8), _u16(data, at + 28),
                                                            _u16(data, at + 30), _u16(data, at + 32))
        central = 46 + name_length + extra_length + comment_length
        info = infos[index] if index < len(infos) else None
        if info is None:
            raise ValueError(f"central record {index} is not in zipfile's list")
        local = info.header_offset
        if data[local:local + 4] != b"PK\x03\x04":
            raise ValueError(f"local header of entry {index} has no signature")
        local_extra = data[local + 30 + _u16(data, local + 26):local + 30 + _u16(data, local + 26) + _u16(data, local + 28)]
        header = 30 + _u16(data, local + 26) + _u16(data, local + 28)
        descriptor = 0
        if flags & 0x08:
            end = local + header + info.compress_size
            wide = _has_zip64_field(local_extra)
            descriptor = (20 if wide else 12) + (4 if data[end:end + 4] == b"PK\x07\x08" else 0)
        spans.append((local, header + info.compress_size + descriptor))
        spans.append((at, central))
        entries.append((info.filename, header + info.compress_size + descriptor + central, info.compress_size))
        at += central
    if at - cd_offset != cd_size:
        problems.append(f"central directory walk {at - cd_offset} bytes, the end record says {cd_size}")

    spans += records
    spans.sort()
    covered, gaps, cursor = 0, 0, 0
    for start, length in spans:
        if start < cursor:
            raise ValueError("ZIP records overlap")
        gaps += start - cursor
        covered += length
        cursor = start + length
    gaps += size - cursor
    return {"size": size, "entries": entries, "records": sum(length for _, length in records), "gaps": gaps,
            "problems": problems}


def _has_zip64_field(extra):
    at = 0
    while at + 4 <= len(extra):
        tag, length = _u16(extra, at), _u16(extra, at + 2)
        if tag == 0x0001:
            return True
        at += 4 + length
    return False


def zipinfo_listing(path):
    """Compressed sizes of the entries by the system `zipinfo -l` (Info-ZIP), in central directory order, and its
    total line. None when zipinfo is not there."""
    tool = shutil.which("zipinfo")
    if tool is None:
        return None
    output = subprocess.run([tool, "-l", path], capture_output=True, check=False).stdout.decode("utf-8", "replace")
    sizes, total = [], None
    for line in output.splitlines():
        fields = line.split(None, 9)
        if len(fields) == 10 and fields[0][:1] in "-dl?" and fields[5].isdigit() and fields[3].isdigit():
            sizes.append(int(fields[5]))
        match = re.match(r"\s*([\d,]+) files?, ([\d,]+) bytes uncompressed, ([\d,]+) bytes compressed", line)
        if match:
            total = int(match.group(3).replace(",", ""))
    return {"sizes": sizes, "total": total}


def weight_map(binary, path):
    """A-01 report of `xlopt analyze --format json` (user profile: part names in clear; the report stays in memory)."""
    completed = subprocess.run([binary, "analyze", path, "--format", "json"], capture_output=True, check=False)
    if completed.returncode != 0:
        raise ValueError(f"xlopt exit {completed.returncode}")
    report = json.loads(completed.stdout)
    for module in report.get("modules", []):
        if module.get("module") == "A-01" and module.get("report"):
            return module["report"]
    raise ValueError("no A-01 report in the JSON")


def check_weight(binary, corpus, file, path):
    """Lines to print and the number of unexplained differences for one book."""
    label = file
    a01 = weight_map(binary, path)
    zb = zip_bytes(path)
    listing = zipinfo_listing(path)
    lines, bad = [], 0

    def fail(text):
        nonlocal bad
        bad += 1
        lines.append("  DIFF " + text)

    categories = {c["category"]: c for c in a01["categories"]}
    total = sum(c["footprint"] for c in a01["categories"])
    independent = sum(f for _, f, _ in zb["entries"]) + zb["records"] + zb["gaps"]
    lines.append(f"{label}: file {zb['size']} B (stat); A-01 Σ categories {total}; independent Σ {independent}; "
                 f"{len(zb['entries'])} entries")
    if not (zb["size"] == total == independent == a01["fileSize"]):
        fail(f"file size {zb['size']}, A-01 fileSize {a01['fileSize']}, Σ A-01 {total}, Σ independent {independent}")
    for problem in zb["problems"]:
        fail(problem)

    compressed = sum(c for _, _, c in zb["entries"])
    a01_compressed = sum(c["compressedSize"] for c in a01["categories"])
    if listing is None:
        lines.append("  zipinfo: not found, skipped")
    else:
        if listing["sizes"] != [c for _, _, c in zb["entries"]]:
            fail(f"zipinfo -l lists {len(listing['sizes'])} sizes that differ from the central directory")
        lines.append(f"  compressed data: zipinfo {listing['total']}, central directory {compressed}, A-01 {a01_compressed}")
        if not (listing["total"] == compressed == a01_compressed):
            fail("compressed totals differ")

    parts = {p["name"].lstrip("/"): p for p in a01["parts"]}
    names = {name for name, _, _ in zb["entries"]}
    names = {name for name in names if not (name.endswith("/") and name not in parts)}
    if set(parts) != names:
        fail(f"{len(names - set(parts))} ZIP entries are not A-01 parts, {len(set(parts) - names)} A-01 parts are not entries")
    by_path, by_a01, moved = {}, {}, {}
    wrong, folders = 0, (0, 0)
    for name, footprint, size in zb["entries"]:
        if name.endswith("/") and size == 0 and name not in parts:
            # A folder entry is not an OPC part (ECMA-376 Part 2, 6.2.2: parts are named by their ZIP items; a folder
            # item names no part): A-01 adds its bytes to zipOverhead. Counted here, apart from the path table.
            folders = (folders[0] + 1, folders[1] + footprint)
            continue
        part = parts.get(name)
        guess = path_category(name)
        by_path[guess] = by_path.get(guess, 0) + footprint
        if part is None:
            continue
        if part["footprint"] != footprint:
            wrong += 1
        by_a01[part["category"]] = by_a01.get(part["category"], 0) + footprint
        if part["category"] != guess:
            key = (guess, part["category"])
            count, size = moved.get(key, (0, 0))
            moved[key] = (count + 1, size + footprint)
    if wrong:
        fail(f"{wrong} parts have a different footprint in A-01")
    by_a01["zipOverhead"] = by_path["zipOverhead"] = zb["records"] + folders[1]
    if folders[0]:
        lines.append(f"  folder entries: {folders[0]}, {folders[1]} B — not parts, A-01 counts them in zipOverhead")
    by_a01["unaccounted"] = by_path["unaccounted"] = zb["gaps"]

    lines.append(f"  {'category':<16} {'A-01':>12} {'independent':>12} {'by path':>12}  parts  share")
    for name in sorted(set(categories) | set(by_path) | set(by_a01), key=lambda c: -categories.get(c, {}).get("footprint", 0)):
        mine = categories.get(name, {}).get("footprint", 0)
        if not (mine or by_a01.get(name) or by_path.get(name)):
            continue
        share = f"{100 * mine / total:5.1f} %" if total else ""
        lines.append(f"  {name:<16} {mine:>12} {by_a01.get(name, 0):>12} {by_path.get(name, 0):>12}  "
                     f"{categories.get(name, {}).get('partCount', 0):>5}  {share}")
        if mine != by_a01.get(name, 0):
            fail(f"{name}: A-01 {mine}, the same parts counted independently {by_a01.get(name, 0)}")
    explained = dict(by_path)
    for (guess, actual), (count, size) in sorted(moved.items()):
        lines.append(f"  moved by relationship: {count} part(s), {size} B — path says {guess}, A-01 says {actual}")
        explained[guess] = explained.get(guess, 0) - size
        explained[actual] = explained.get(actual, 0) + size
    for name in set(explained) | set(by_a01):
        if explained.get(name, 0) != by_a01.get(name, 0):
            fail(f"{name}: path sum after the moves {explained.get(name, 0)} ≠ {by_a01.get(name, 0)}")
    top = sorted(a01["parts"], key=lambda p: -p["footprint"])[:3]
    shown = ", ".join(f"{p['name'] if corpus == 'public' else p['category']} {p['footprint']} B" for p in top)
    lines.append(f"  top-3 parts: {shown}")
    lines.append(f"  {'OK: 0 unexplained differences' if not bad else f'FAILED: {bad} unexplained difference(s)'}")
    return lines, bad


def weightcheck_command(args):
    binary = args.xlopt or os.path.join(REPO, ".build", "release", "xlopt")
    if not os.access(binary, os.X_OK):
        sys.exit(f"weightcheck: {binary} is not executable; run `swift build -c release --product xlopt`")
    if args.files:
        books = [("public", os.path.basename(f), f) for f in args.files]
    elif args.gate:
        with open(os.path.join(args.corpus_dir, "gates.json"), encoding="utf-8") as handle:
            books = [(e["corpus"], e["file"], os.path.join(args.corpus_dir, e["corpus"], e["file"]))
                     for e in json.load(handle)[args.gate]]
    else:
        books = [(corpus, file, os.path.join(args.corpus_dir, corpus, file)) for corpus, file, _ in WEIGHT_SET]
        for corpus, file, why in WEIGHT_SET:
            print(f"# {file}: {why}")
    failed, checked, skipped = 0, 0, 0
    for corpus, file, path in books:
        try:
            lines, bad = check_weight(binary, corpus, file, path)
        except (ValueError, OSError, json.JSONDecodeError) as error:
            import zipfile
            if args.gate and (isinstance(error, zipfile.BadZipFile) or "xlopt exit 2" in str(error) or "end of central" in str(error)):
                skipped += 1
                print(f"{file}: skipped ({type(error).__name__}: not a readable ZIP or rejected by xlopt)")
                continue
            lines, bad = [f"{file}: ERROR {type(error).__name__}: {error}"], 1
        checked += 1
        failed += 1 if bad else 0
        print("\n".join(lines))
    print(f"weightcheck: {checked} books, {failed} with unexplained differences" + (f", {skipped} skipped" if skipped else ""))
    return 1 if failed else 0


# MARK: command line


# MARK: optimize (design 2.2, T13)

# ECMA-376 Part 1: attributes in the relationships namespace that META-001 knows (T12 note). A name outside this list
# that holds the id of a printerSettings relationship stays in the sheet, and L1 refuses the result.
KNOWN_R_ATTRIBUTES = {"id", "embed", "link", "pict", "dm", "lo", "qs", "cs", "href"}
R_NAMESPACES = ("http://schemas.openxmlformats.org/officeDocument/2006/relationships",
                "http://purl.oclc.org/ooxml/officeDocument/relationships")
OPTIMIZE_MIN_SAVING = 0.23  # PKG-001 item 11: the private corpus gets at least 23 % smaller


def _xml_encoding(head):
    if head.startswith((b"\xff\xfe", b"\xfe\xff")) or (len(head) >= 2 and (head[0] == 0 or head[1] == 0)):
        return "utf16"
    return "utf8"


def _rels_of(names, read, part):
    """Relationship targets of a part: [(id, type, resolved target)] (the parts the scan needs, not a full OPC model)."""
    import posixpath
    folder, base = posixpath.split(part)
    rels = posixpath.join(folder, "_rels", base + ".rels")
    if rels not in names:
        return []
    text = read(rels).decode("utf-8", errors="replace")
    result = []
    for match in re.finditer(r"<(?:\w+:)?Relationship\b([^>]*)>", text):
        attributes = dict(re.findall(r'(\w+)\s*=\s*["\']([^"\']*)["\']', match.group(1)))
        target = attributes.get("Target", "")
        resolved = posixpath.normpath(target.lstrip("/") if target.startswith("/") else posixpath.join(folder, target))
        result.append((attributes.get("Id", ""), attributes.get("Type", ""), resolved))
    return result


def scan_book(path):
    """An independent look at the risks of T12: XML parts in UTF-16 that 0.2 may edit (`XMLSplice` refuses them) and
    attributes of the relationships namespace with names META-001 does not know, in sheets with printer settings.
    Returns names of parts and attributes only, never content."""
    import zipfile
    try:
        archive = zipfile.ZipFile(path)
        names = set(archive.namelist())
    except Exception as error:  # noqa: BLE001 — a damaged archive is Preflight's business
        return {"zip": False, "error": type(error).__name__}

    def read(name):
        return archive.read(name)

    try:
        utf16 = []
        for name in sorted(names):
            if name.endswith((".xml", ".rels", ".vml")) or name == "[Content_Types].xml":
                with archive.open(name) as handle:
                    if _xml_encoding(handle.read(4)) == "utf16":
                        utf16.append(name)
        printer_sheets, unknown = [], {}
        for name in sorted(names):
            if not name.endswith(".xml") or "/worksheets/" not in name and "/chartsheets/" not in name \
                    and "/dialogsheets/" not in name and "/macrosheets/" not in name:
                continue
            relationships = _rels_of(names, read, name)
            printer_ids = {rid for rid, kind, _ in relationships if kind.endswith("/printerSettings")}
            if not printer_ids:
                continue
            printer_sheets.append(name)
            data = read(name)
            text = data.decode("utf-16" if _xml_encoding(data[:4]) == "utf16" else "utf-8", errors="replace")
            prefixes = set(re.findall(r'xmlns:([\w.\-]+)\s*=\s*["\'](?:%s)["\']' % "|".join(map(re.escape, R_NAMESPACES)), text))
            for prefix in prefixes:
                for attribute, value in re.findall(r'\s%s:([\w.\-]+)\s*=\s*["\']([^"\']*)["\']' % re.escape(prefix), text):
                    if attribute not in KNOWN_R_ATTRIBUTES and value in printer_ids:
                        unknown.setdefault(name, set()).add(attribute)
        return {"zip": True, "utf16": utf16, "printerSheets": printer_sheets,
                "unknownRAttributes": {sheet: sorted(found) for sheet, found in unknown.items()}}
    except Exception as error:  # noqa: BLE001
        return {"zip": True, "error": type(error).__name__}
    finally:
        archive.close()


def optimize_summary(rows, scans):
    """Aggregates only: counts, codes, sizes. Books are named by corpus file name (cNNN for the private one)."""
    summary = {}
    for corpus in CORPORA:
        mine = [row for row in rows if row["corpus"] == corpus]
        if not mine:
            continue
        status = {}
        for row in mine:
            status[row["status"]] = status.get(row["status"], 0) + 1
        allowed = [row for row in mine if row["status"] not in ("notWritable", "blocked")]
        written = [row for row in mine if row["status"] == "written"]
        source = sum(row["sourceSize"] for row in written)
        result = sum(row["resultSize"] for row in written)
        saved_by_kind = {}
        for row in written:
            for kind, count in row.get("partsByKind", {}).items():
                saved_by_kind[kind] = saved_by_kind.get(kind, 0) + count
        blockers, refusals, offered, reasons = {}, [], {}, {}
        for row in mine:
            for blocker in row.get("blockers", []):
                blockers[blocker] = blockers.get(blocker, 0) + 1
            if "refusal" in row:
                refusals.append({"file": row["file"], **row["refusal"],
                                 "fallback": {key: row.get("fallback", {}).get(key)
                                              for key in ("status", "l1Passed", "saved")}})
            for opportunity in row.get("offered", []):
                offered[opportunity["id"]] = offered.get(opportunity["id"], 0) + 1
            for finding in row.get("findings", []):
                if finding["code"] in ("META-001.printerSettingsPresent", "PKG-001.partSkipped"):
                    key = f"{finding['code']}:{(finding['arguments'] or ['?'])[-1]}"
                    reasons[key] = reasons.get(key, 0) + 1
        utf16_books = sorted(row["file"] for row in mine if scans.get((corpus, row["file"]), {}).get("utf16"))
        utf16_edited = sorted(row["file"] for row in mine
                              if any(item["encoding"] == "utf16" for item in row.get("editedEncodings", [])))
        unknown_r = {row["file"]: scans[(corpus, row["file"])]["unknownRAttributes"] for row in mine
                     if scans.get((corpus, row["file"]), {}).get("unknownRAttributes")}
        summary[corpus] = {
            "books": len(mine), "status": status, "allowed": len(allowed), "written": len(written),
            "l1Passed": sum(1 for row in written if row.get("l1Passed")),
            "l1Failures": sorted({failure for row in written for failure in row.get("l1Failures", [])}),
            "reopenedWithBlockers": sorted(row["file"] for row in written if row.get("reopenedBlockers")),
            "sourceBytes": source, "resultBytes": result,
            "saving": round(1 - result / source, 4) if source else None,
            "partsByKind": saved_by_kind, "blockers": blockers, "refusals": refusals, "offered": offered,
            "skipReasons": reasons, "utf16Books": utf16_books, "utf16Edited": utf16_edited,
            "unknownRAttributes": unknown_r,
            "printerSheetBooks": sum(1 for row in mine if scans.get((corpus, row["file"]), {}).get("printerSheets")),
            "seconds": round(sum(row.get("seconds", row.get("proposeSeconds", 0) + row.get("executeSeconds", 0)
                                         + row.get("secondSeconds", 0))
                                 for row in mine), 1),
        }
        if any("proposeSeconds" in row for row in mine):
            summary[corpus].update(range_totals(written))
    return summary


def range_totals(written):
    """The rules of the sheets over the written books (catalog 0.3): what the plans remove (`Executor` refuses a sheet
    whose cut gives other numbers), the books and sheets touched, the saving by operation, L2 and the second run."""
    removed, saved, books = {}, {}, {}
    for row in written:
        for key, count in row.get("removed", {}).items():
            removed[key] = removed.get(key, 0) + count
        for operation, count in row.get("savedByOperation", {}).items():
            saved[operation] = saved.get(operation, 0) + count
            books[operation] = books.get(operation, 0) + 1
    sheets = {key[len("sheets"):] or "any": removed.pop(key)
              for key in [key for key in removed if key.startswith("sheets")]}
    return {
        "removed": removed, "sheetsTouched": sheets, "booksByOperation": books, "savedByOperation": saved,
        "overhead": sum(row.get("overhead", 0) for row in written),
        "booksWithRanges": sum(1 for row in written if row.get("removed")),
        "grown": sorted(row["file"] for row in written if row["resultSize"] > row["sourceSize"]),
        "l2Sheets": sum(row.get("l2Sheets", 0) for row in written),
        "l2Passed": sum(1 for row in written if row.get("l2") == []),
        "l2Failures": {row["file"]: row["l2"] for row in written if row.get("l2")},
        "leftInCopy": {row["file"]: row["left"] for row in written if row.get("left")},
        "slowestSeconds": round(max((row.get("executeSeconds", 0) for row in written), default=0), 1),
    }


GATE_OUTCOMES = {"written": "written", "nothingOffered": "nothing", "blocked": "blocked", "notWritable": "rejected"}


def gate_outcomes(args, rows):
    """The books of the set whose row is not the outcome the set names: codes only. A refusal of the plan or of the
    write is none of the four outcomes, so it is always reported."""
    with open(os.path.join(args.corpus_dir, "gates.json"), encoding="utf-8") as handle:
        entries = json.load(handle)[args.gate]
    wanted = {(entry["corpus"], entry["file"]): entry.get("outcome") for entry in entries}
    seen = [(row["corpus"], row["file"]) for row in rows]
    found = [f"{corpus}/{book_name(corpus, file)}: no row" for corpus, file in sorted(set(wanted) - set(seen))]
    for row in rows:
        key = (row["corpus"], row["file"])
        name = f"{row['corpus']}/{book_name(*key)}"
        if key not in wanted:
            found.append(f"{name}: a row of a book the set does not hold")
        elif wanted[key] and GATE_OUTCOMES.get(row["status"]) != wanted[key]:
            found.append(f"{name}: {row['status']}, the set says {wanted[key]}")
    found += [f"{corpus}/{book_name(corpus, file)}: two rows" for corpus, file in sorted(set(seen))
              if seen.count((corpus, file)) > 1]
    return found


def optimize_command(args):
    """Every operation of a catalog with every confirmation on every selected book, results in a temporary folder that
    is deleted at the end: 0.2 is PKG-003, META-001, PKG-001 (PackagingCorpusTests), 0.3 adds RANGE-001, -002, -003
    with L2 and a second run over the copy (RangeCorpusTests). Prints aggregates; `--summary` keeps them as JSON.
    `--gate` takes the books of one set of gates.json and, where the set says what each must come to, checks it.
    `--selection default` takes only what is selected before any confirmation, as `xlopt optimize` without
    `--confirm` does (0.3); the outcomes of a set are those of `all`."""
    if args.selection != "all" and (args.catalog != "0.3" or args.gate):
        sys.exit("optimize: --selection default is for --catalog 0.3 without --gate")
    args.only_gate = bool(args.gate)
    manifests = {corpus: load_manifest(args.corpus_dir, corpus) for corpus in CORPORA}
    entries = select(args, manifests)
    if not entries:
        sys.exit("optimize: no books selected")
    scratch = tempfile.mkdtemp(prefix="xlopt-optimize-")
    try:
        listing = os.path.join(scratch, "books.tsv")
        scans = {}
        with open(listing, "w", encoding="utf-8") as handle:
            for entry in entries:
                path = os.path.join(args.corpus_dir, entry["corpus"], entry["file"])
                if args.gate and sha256_of(path) != entry["sha256"]:
                    name = book_name(entry["corpus"], entry["file"])
                    sys.exit(f"optimize: {entry['corpus']}/{name}: SHA-256 differs from {args.gate}")
                handle.write(f"{entry['corpus']}\t{path}\t{entry['file']}\n")
                scans[(entry["corpus"], entry["file"])] = scan_book(path)
        report = os.path.join(scratch, "report.jsonl")
        environment = dict(os.environ)
        environment.update({"XLOPT_OPTIMIZE_LIST": listing, "XLOPT_OPTIMIZE_OUT": os.path.join(scratch, "out"),
                            "XLOPT_OPTIMIZE_REPORT": report, "XLOPT_OPTIMIZE_SELECTION": args.selection})
        suite = "PackagingCorpusTests" if args.catalog == "0.2" else "RangeCorpusTests/everyBookOfTheList"
        command = [os.path.join(TOOLS, "test.sh"), "--filter", suite]
        if args.release:  # libdeflate and the XML lexer at -O; @testable needs -enable-testing
            command += ["-c", "release", "-Xswiftc", "-enable-testing"]
        print(f"optimize: {len(entries)} books, {' '.join(command[1:])}", flush=True)
        started = time.perf_counter()
        log = os.path.join(scratch, "swift.log")
        with open(log, "wb") as handle:
            code = subprocess.run(command, cwd=REPO, env=environment, stdout=handle, stderr=subprocess.STDOUT).returncode
        rows = []
        if os.path.isfile(report):
            with open(report, encoding="utf-8") as handle:
                rows = [json.loads(line) for line in handle if line.strip()]
        if len(rows) != len(entries):
            with open(log, encoding="utf-8", errors="replace") as handle:
                tail = handle.read()[-3000:]
            # the log may name a private book only by cNNN: the test prints corpus/name labels
            print(f"optimize: {len(rows)} of {len(entries)} rows, swift exit {code}\n{tail}")
            return 1
        summary = optimize_summary(rows, scans)
        summary["swiftExit"] = code
        summary["minutes"] = round((time.perf_counter() - started) / 60, 1)
        summary["commit"] = git_commit()
        summary["selection"] = args.selection
        print(json.dumps(summary, ensure_ascii=False, indent=1, sort_keys=True))
        if args.summary:
            atomic_write(args.summary, json.dumps(summary, ensure_ascii=False, indent=1, sort_keys=True) + "\n")
        if args.rows:
            atomic_write(args.rows, "".join(json.dumps(row, sort_keys=True) + "\n" for row in rows))
        failed = code != 0
        if args.gate:
            unexpected = gate_outcomes(args, rows)
            for line in unexpected:
                print(f"  FAIL {line}")
            print(f"optimize: {args.gate}: {len(rows)} rows, {len(unexpected)} differences from the set")
            failed = failed or bool(unexpected)
        for corpus, part in summary.items():
            if corpus not in CORPORA:
                continue
            if part["l1Passed"] != part["written"] or part["refusals"] or part["reopenedWithBlockers"]:
                failed = True
            if args.catalog == "0.3" and (part["l2Passed"] != part["written"] or part["leftInCopy"]):
                failed = True
            if corpus == "private" and not args.files and (part["saving"] or 0) < OPTIMIZE_MIN_SAVING:
                failed = True
        print("optimize: " + ("FAILED" if failed else "ok"))
        return 1 if failed else 0
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


# MARK: accuracy (Q-04, T19)

ACCURACY_LIMIT = 0.20  # Q-04: the error of the total estimate on the gate set


def accuracy_totals(rows):
    """The estimate shown before the dry run against the dry run, summed over the books: in all and by operation."""
    offered = [row for row in rows if "guessTotal" in row]
    guess, measured = sum(r["guessTotal"] for r in offered), sum(r["measuredTotal"] for r in offered)
    by_operation = {}
    for row in offered:
        for operation, bytes_ in row["guess"].items():
            total = by_operation.setdefault(operation, {"books": 0, "guess": 0, "measured": 0})
            total["books"] += 1
            total["guess"] += max(0, bytes_)
            total["measured"] += row["measured"].get(operation, 0)
    for total in by_operation.values():
        total["error"] = round(total["guess"] / total["measured"] - 1, 4) if total["measured"] > 0 else None
    errors = sorted(abs(r["guessTotal"] - r["measuredTotal"]) / r["measuredTotal"]
                    for r in offered if r["measuredTotal"] > 0)
    return {
        "books": len(offered), "guess": guess, "measured": measured,
        "error": round(guess / measured - 1, 4) if measured > 0 else None,
        "bookErrorMedian": round(errors[len(errors) // 2], 4) if errors else None,
        "bookErrorP90": round(errors[len(errors) * 9 // 10], 4) if errors else None,
        "byOperation": by_operation,
    }


def accuracy_command(args):
    """The heuristic estimate of catalog 0.3 against the dry run (RangeHeuristicTests). The books are split into two
    halves by the last hex digit of their SHA-256, even and odd: a change of a heuristic is chosen on one half and
    checked on the other. Fails when the total error of the set, or of a half, is over 20 %."""
    args.only_gate = bool(args.gate)
    manifests = {corpus: load_manifest(args.corpus_dir, corpus) for corpus in CORPORA}
    entries = select(args, manifests)
    if not entries:
        sys.exit("accuracy: no books selected")
    scratch = tempfile.mkdtemp(prefix="xlopt-accuracy-")
    try:
        listing = os.path.join(scratch, "books.tsv")
        half = {}
        with open(listing, "w", encoding="utf-8") as handle:
            for entry in entries:
                path = os.path.join(args.corpus_dir, entry["corpus"], entry["file"])
                handle.write(f"{entry['corpus']}\t{path}\t{entry['file']}\n")
                half[(entry["corpus"], entry["file"])] = int(entry["sha256"][-1], 16) % 2
        report = os.path.join(scratch, "report.jsonl")
        environment = dict(os.environ)
        environment.update({"XLOPT_ACCURACY_LIST": listing, "XLOPT_ACCURACY_OUT": report})
        command = [os.path.join(TOOLS, "test.sh"), "--filter", "RangeHeuristicTests/everyBookOfTheList"]
        if args.release:
            command += ["-c", "release", "-Xswiftc", "-enable-testing"]
        print(f"accuracy: {len(entries)} books, {' '.join(command[1:])}", flush=True)
        log = os.path.join(scratch, "swift.log")
        with open(log, "wb") as handle:
            code = subprocess.run(command, cwd=REPO, env=environment, stdout=handle, stderr=subprocess.STDOUT).returncode
        rows = []
        if os.path.isfile(report):
            with open(report, encoding="utf-8") as handle:
                rows = [json.loads(line) for line in handle if line.strip()]
        if len(rows) != len(entries):
            with open(log, encoding="utf-8", errors="replace") as handle:
                print(f"accuracy: {len(rows)} of {len(entries)} rows, swift exit {code}\n{handle.read()[-3000:]}")
            return 1
        if args.rows:
            atomic_write(args.rows, "".join(json.dumps(row, sort_keys=True) + "\n" for row in rows))
        summary = {"all": accuracy_totals(rows), "commit": git_commit(), "errors": sum(1 for r in rows if "error" in r)}
        for number, name in ((0, "halfEven"), (1, "halfOdd")):
            summary[name] = accuracy_totals([r for r in rows if half[(r["corpus"], r["file"])] == number])
        print(json.dumps(summary, ensure_ascii=False, indent=1, sort_keys=True))
        over = [name for name in ("all", "halfEven", "halfOdd")
                if summary[name]["error"] is None or abs(summary[name]["error"]) > ACCURACY_LIMIT]
        failed = code != 0 or bool(over)
        print("accuracy: " + (f"FAILED {over}" if failed else "ok"))
        return 1 if failed else 0
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


# MARK: anonymize (design 2.6, T10)

ANONYMIZE_TIMEOUT = 600  # seconds per book: the 100 MB synthetic book is measured too
# Refusals that are expected on a corpus: the book cannot be read or written at all, or holds content that is refused
# without --scrub-opaque (АН-2 = А), or is .xlsb (АН-6 = А), or has XML neither in UTF-8 nor UTF-16 custom XML (UTF-16
# custom XML is rewritten since the owner's decision of 20.12.2026). Anything else is a failure.
ANONYMIZE_EXPECTED = {"rejected", "unsupportedFormat", "notWritable", "writeBlocked", "opaqueContent",
                      "unsupportedEncoding", "unreadable"}
# A-1 finds words in a DEVMODE (`printerSettings*.bin`). Its driver data is filled from the key since the owner's
# decision of 20.12.2026 (T10), so this is no longer expected: the reason stays as a guard, counted apart.
DEVMODE_RESIDUE = "residue:/xl/printerSettings/*.bin"


def _refusal_reason(row):
    """The reason of a refusal row: a residue in DEVMODE alone is `devmodeResidue`."""
    reason = row.get("reason") or row.get("refusal") or row["outcome"]
    if reason == "validationFailed" and row.get("auditParts") and set(row["auditParts"]) == {DEVMODE_RESIDUE} \
            and not row.get("l1Failures"):
        reason = "devmodeResidue"
    return reason
XML_SUFFIXES = (".xml", ".rels", ".vml")
# With --scrub-opaque a filler stands where VBA and pictures that are not raster ones (EMF, WMF in embeddings) were:
# `analyze` then sees no compound file and an unreadable header there. That is the meaning of АН-2, not a failure.
SCRUB_CODES = {"A-02.vbaProjectNotCfb", "A-03.unreadableImageHeader", "A-03.exactDuplicates"}
VALUE_WORD = re.compile(rb'>([^<]{4,})<|="([^"]{4,})"')


def _part_kind(part):
    """A part name without its own name: the folder with numbers folded and the extension, `/xl/embeddings/*.bin`.
    A file name inside a book may be a user's word; the folder of the formats is not."""
    folder, _, name = part.rpartition("/")
    extension = name.rpartition(".")[2].lower() if "." in name else ""
    if extension not in PART_EXTENSIONS:
        extension = "*"  # an embedded file keeps the extension its author gave it
    return f"{re.sub(r'[0-9]+', '#', folder)}/*.{extension}"


PART_EXTENSIONS = {"xml", "rels", "vml", "bin", "data", "sigs", "png", "jpeg", "jpg", "gif", "bmp", "tif", "tiff",
                   "emf", "wmf", "svg", "wdp", "xlsx", "xlsm", "xlsb", "docx", "docm", "pptx", "pptm", "vsdx"}


def _zip_entries(path):
    """[(name, compress_type, compress_size, file_size, crc)] in order, or None when zipfile cannot read it."""
    import zipfile
    try:
        with zipfile.ZipFile(path) as archive:
            return [(i.filename, i.compress_type, i.compress_size, i.file_size, i.CRC) for i in archive.infolist()]
    except Exception:  # noqa: BLE001 — Preflight decides what a damaged archive is
        return None


def _zip_ok(path):
    import zipfile
    try:
        with zipfile.ZipFile(path) as archive:
            return archive.testzip() is None
    except Exception:  # noqa: BLE001
        return False


def _comparable(report):
    """What anonymization must not change in `xlopt analyze --format json` (design 2.6, 9): verdicts, module statuses,
    the multiset of finding codes, the numbers of A-02 and A-03 and the part counts of A-01 (not its footprints and
    the file size: they follow the compressed size)."""
    m = meaning(report)
    numbers = {module: {k: v for k, v in values.items() if not k.startswith(("footprint.", "fileSize"))}
               for module, values in m["numbers"].items()}
    return {"verdict": m["verdict"], "format": m["format"], "status": m["status"], "codes": m["codes"],
            "numbers": numbers}


def _analyze_json(binary, path, out, timeout):
    result = spawn([binary, "analyze", path, "--format", "json"], out, timeout)
    if result["exit"] not in (0, 3):
        return None
    try:
        with open(out, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return None


def anonymize_book(entry, source, binary, scratch, key_file, timeout, scrub):
    """One book: `xlopt anonymize` as a process, then an independent look at the copy. Returns a row of codes and
    numbers only; the copy and the reports are deleted before the next book."""
    corpus, file = entry["corpus"], entry["file"]
    work = tempfile.mkdtemp(dir=scratch)
    try:
        target, report_path = os.path.join(work, "copy" + os.path.splitext(file)[1]), os.path.join(work, "r.json")
        argv = [binary, "anonymize", source, "--out", target, "--key-file", key_file, "--confirm", "signedPackage",
                "--format", "json", "--report", report_path] + (["--scrub-opaque"] if scrub else [])
        before = sha256_of(source)
        run = spawn(argv, os.path.join(work, "stdout"), timeout)
        row = {"corpus": corpus, "file": file, "exit": run["exit"], "seconds": run["seconds"], "rss": run["rss"],
               "timeout": run["timeout"], "size": os.path.getsize(source), "problems": []}
        if sha256_of(source) != before:
            row["problems"].append("source-changed")
        try:
            with open(report_path, encoding="utf-8") as handle:
                report = json.load(handle)
        except (OSError, ValueError):
            report = None
        if report is None:
            row["outcome"] = "noReport"
            row["problems"].append(f"no-report-exit-{run['exit']}")
            return row
        row["outcome"] = report["outcome"]
        row["refusal"] = (report.get("refusal") or {}).get("code")
        row["auditFailures"] = sorted({failure["code"] for failure in report.get("auditFailures", [])})
        # where: the part name with its numbers folded (`xl/printerSettings/printerSettings#.bin`), never content
        row["auditParts"] = sorted({f"{failure['code']}:{_part_kind(failure.get('part') or '-')}"
                                    for failure in report.get("auditFailures", [])})
        row["keptTextLike"] = [[k["element"], k["attribute"], k["count"]] for k in report.get("keptTextLike", [])]
        row["sampled"] = report.get("auditSampled", False)
        row["l1Failures"] = sorted({f.get("check", f.get("code", "?")) if isinstance(f, dict) else str(f)
                                    for f in (report.get("l1") or {}).get("failures", [])})
        row["rewrittenByKind"] = {c["name"]: c["count"] for c in report.get("rewrittenByKind", [])}
        row["refusalParts"] = sorted({_part_kind(part) for part in (report.get("refusal") or {}).get("parts", [])})
        if report["outcome"] != "written":
            reason = row["refusal"] or report["outcome"]
            if report["outcome"] == "blocked" and not row["refusal"] and report.get("writeBlockers"):
                reason = "writeBlocked"
            row["reason"] = reason
            row["reason"] = _refusal_reason(row)
            if row["reason"] not in ANONYMIZE_EXPECTED:
                row["problems"].append(f"refused-{row['reason']}")
            if row["auditFailures"] and row["reason"] != "devmodeResidue":
                row["problems"].append("audit-" + "-".join(row["auditFailures"]))
            if row["l1Failures"]:
                row["problems"].append("l1")
            return row
        if run["exit"] != 0 or not os.path.isfile(target):
            row["problems"].append("written-without-file")
            return row
        # an independent look: the same entries in the same order and sizes, CRC, compressed sizes by kind
        src, out = _zip_entries(source), _zip_entries(target)
        if src is None or out is None or not _zip_ok(target):
            row["problems"].append("zip-unreadable")
            return row
        if [e[0] for e in src] != [e[0] for e in out]:
            row["problems"].append("entries-differ")
        elif [e[3] for e in src] != [e[3] for e in out]:
            row["problems"].append("uncompressed-size-differs")
        else:
            changed = {"xml": [0, 0, 0], "other": [0, 0, 0]}  # parts, compressed before, after
            stored = {"xml": 0, "other": 0}
            same_codec = [0, 0]  # zlib-9 of the changed XML parts before and after: the replacement alone
            import zipfile
            import zlib
            with zipfile.ZipFile(source) as before_zip, zipfile.ZipFile(target) as after_zip:
                for a, b in zip(src, out):
                    if a[4] != b[4] and a[0].lower().endswith(XML_SUFFIXES):
                        same_codec[0] += len(zlib.compress(before_zip.read(a[0]), 9))
                        same_codec[1] += len(zlib.compress(after_zip.read(b[0]), 9))
            row["xmlZlib9"] = same_codec
            for a, b in zip(src, out):
                if a[4] == b[4]:
                    continue
                kind = "xml" if a[0].lower().endswith(XML_SUFFIXES) else "other"
                changed[kind][0] += 1
                changed[kind][1] += a[2]
                changed[kind][2] += b[2]
                if a[1] == 0 and a[3] > 0:
                    stored[kind] += 1
            row["changed"] = changed
            row["storedRewritten"] = stored
        row["sourceCompressed"], row["resultCompressed"] = os.path.getsize(source), os.path.getsize(target)
        # analyze before and after: the same structure
        old = _analyze_json(binary, source, os.path.join(work, "a.json"), timeout)
        new = _analyze_json(binary, target, os.path.join(work, "b.json"), timeout)
        if old is None or new is None:
            row["problems"].append("analyze-failed")
        else:
            a, b = _comparable(old), _comparable(new)
            row["analyzeDiff"] = sorted(key for key in a if a[key] != b[key])
            if row["analyzeDiff"]:
                codes = {code for code in set(a["codes"]) | set(b["codes"])
                         if a["codes"].get(code) != b["codes"].get(code)}
                row["analyzeCodes"] = sorted(codes)
                if not (scrub and codes and codes <= SCRUB_CODES and set(row["analyzeDiff"]) <= {"codes", "numbers"}):
                    row["problems"].append("analyze-differs")
        if row["sampled"]:
            row["problems"].append("audit-sampled")
        return row
    finally:
        shutil.rmtree(work, ignore_errors=True)


def _quantiles(values):
    if not values:
        return None
    ordered = sorted(values)

    def at(q):
        return round(ordered[min(len(ordered) - 1, int(q * (len(ordered) - 1) + 0.5))], 4)

    return {"n": len(ordered), "min": ordered[0], "p25": at(0.25), "median": at(0.5), "p75": at(0.75),
            "p90": at(0.9), "max": ordered[-1]}


def anonymize_summary(rows):
    """Aggregates only: counts, codes, XML names of elements and attributes, sizes. No book is named."""
    summary = {}
    for corpus in CORPORA:
        mine = [row for row in rows if row["corpus"] == corpus]
        if not mine:
            continue
        written = [row for row in mine if row["outcome"] == "written"]
        reasons, kept, problems, audit_parts, refusal_parts = {}, {}, {}, {}, {}
        for row in mine:
            if row["outcome"] != "written":
                reasons[row.get("reason", row["outcome"])] = reasons.get(row.get("reason", row["outcome"]), 0) + 1
            for element, attribute, count in row.get("keptTextLike", []):
                pair = kept.setdefault(f"{element}/@{attribute}", {"books": 0, "count": 0})
                pair["books"] += 1
                pair["count"] += count
            for problem in row["problems"]:
                problems[problem] = problems.get(problem, 0) + 1
            for where in row.get("auditParts", []):
                audit_parts[where] = audit_parts.get(where, 0) + 1
            for where in row.get("refusalParts", []):
                key = f"{row.get('reason')}:{where}"
                refusal_parts[key] = refusal_parts.get(key, 0) + 1
        growth_file = [row["resultCompressed"] / row["sourceCompressed"] - 1 for row in written
                       if row.get("sourceCompressed")]
        growth_xml = [row["changed"]["xml"][2] / row["changed"]["xml"][1] - 1 for row in written
                      if row.get("changed") and row["changed"]["xml"][1] > 0]
        xml_before = sum(row["changed"]["xml"][1] for row in written if row.get("changed"))
        xml_after = sum(row["changed"]["xml"][2] for row in written if row.get("changed"))
        source_bytes = sum(row["sourceCompressed"] for row in written if row.get("sourceCompressed"))
        result_bytes = sum(row["resultCompressed"] for row in written if row.get("resultCompressed"))
        biggest = max(written, key=lambda row: row["size"], default=None)
        analyze_codes = {}
        for row in written:
            for code in row.get("analyzeCodes", []):
                analyze_codes[code] = analyze_codes.get(code, 0) + 1
        summary[corpus] = {
            "books": len(mine), "written": len(written), "refusals": reasons, "problems": problems,
            "auditFailures": sum(1 for row in mine if row.get("auditFailures")),
            "auditFailureParts": audit_parts,
            "refusalParts": dict(sorted(refusal_parts.items(), key=lambda item: (-item[1], item[0]))),
            "growthXmlZlib9": _quantiles([row["xmlZlib9"][1] / row["xmlZlib9"][0] - 1 for row in written
                                          if row.get("xmlZlib9") and row["xmlZlib9"][0] > 0]),
            "xmlZlib9Bytes": [sum(row.get("xmlZlib9", [0, 0])[0] for row in written),
                              sum(row.get("xmlZlib9", [0, 0])[1] for row in written)],
            "l1Failures": sum(1 for row in mine if row.get("l1Failures")),
            "sampled": sum(1 for row in mine if row.get("sampled")),
            "keptTextLike": dict(sorted(kept.items(), key=lambda item: (-item[1]["books"], item[0]))),
            "growthFile": _quantiles(growth_file), "growthXmlParts": _quantiles(growth_xml),
            "compressedBytes": {"before": source_bytes, "after": result_bytes,
                                "growth": round(result_bytes / source_bytes - 1, 4) if source_bytes else None},
            "xmlPartBytes": {"before": xml_before, "after": xml_after,
                             "growth": round(xml_after / xml_before - 1, 4) if xml_before else None},
            "storedRewritten": {kind: sum(row.get("storedRewritten", {}).get(kind, 0) for row in written)
                                for kind in ("xml", "other")},
            "analyzeDiffCodes": analyze_codes,
            "biggestWritten": {"megabytes": round(biggest["size"] / (1 << 20), 1), "seconds": biggest["seconds"],
                               "rssMB": round(biggest["rss"] / (1 << 20))} if biggest else None,
            "secondsTotal": round(sum(row["seconds"] for row in mine), 1),
            "secondsMax": max(row["seconds"] for row in mine),
        }
    return summary


def _value_words(path, wanted):
    """Which of `wanted` (lower case words) stand in a text node or an attribute value of a part of the book."""
    import zipfile
    found = set()
    try:
        with zipfile.ZipFile(path) as archive:
            for info in archive.infolist():
                if not info.filename.lower().endswith(XML_SUFFIXES) or info.file_size > (512 << 20):
                    continue
                data = archive.read(info)
                for match in VALUE_WORD.finditer(data):
                    found |= words((match.group(1) or match.group(2)).decode("utf-8", "replace")) & wanted
    except Exception:  # noqa: BLE001
        pass
    return found


def _source_words():
    """Words of the program itself (Swift sources, this tool): codes, XML names of the rules, keys of the summary."""
    found = set()
    for root, _, names in os.walk(os.path.join(REPO, "Sources")):
        for name in names:
            if name.endswith(".swift"):
                with open(os.path.join(root, name), encoding="utf-8", errors="replace") as handle:
                    found |= words(handle.read())
    with open(os.path.abspath(__file__), encoding="utf-8") as handle:
        found |= words(handle.read())
    return found


def anonymize_leaks(text, entries, corpus_dir):
    """The leak check of the runner (design 1.8) for this mode: a word of the summary that stands in a value of a
    private book (text or attribute), in no value of a public book and nowhere in the program's own text is a leak.
    Only the count is printed. The XML names of A-3 are what it guards: an unknown element of a private book."""
    candidates = words(text) - _source_words()
    private, public = set(), set()
    for entry in entries:
        found = _value_words(os.path.join(corpus_dir, entry["corpus"], entry["file"]), candidates)
        (private if entry["corpus"] == "private" else public).update(found)
    return private - public


def anonymize_command(args):
    """`xlopt anonymize` on every selected book (a release build, the real process), the copy looked at
    independently and deleted. Prints aggregates; `--summary` keeps them as JSON (outside the repository)."""
    manifests = {corpus: load_manifest(args.corpus_dir, corpus) for corpus in CORPORA}
    entries = select(args, manifests)
    for path in args.extra or []:
        entries.append({"corpus": "extra", "file": os.path.abspath(path), "gate": False, "sha256": None})
    if not entries:
        sys.exit("anonymize: no books selected")
    binary = args.xlopt
    if not binary:
        if not args.no_build:
            build = subprocess.run(["swift", "build", "-c", "release", "--product", "xlopt"], cwd=REPO,
                                   capture_output=True, text=True)
            if build.returncode != 0:
                sys.exit("anonymize: `swift build -c release --product xlopt` failed:\n" + build.stderr[-2000:])
        binary = os.path.join(REPO, ".build", "release", "xlopt")
    scratch = tempfile.mkdtemp(prefix="xlopt-anonymize-")
    started = time.perf_counter()
    try:
        key_file = os.path.join(scratch, "key")  # a new key for the run: the copies are deleted anyway
        with open(os.open(key_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as handle:
            handle.write(os.urandom(32))
        print(f"anonymize: {len(entries)} books{' (--scrub-opaque)' if args.scrub_opaque else ''}", flush=True)
        rows = []
        if args.from_rows:
            with open(args.from_rows, encoding="utf-8") as handle:
                rows = [json.loads(line) for line in handle if line.strip()]
            for row in rows:  # rows of an earlier version of this tool: the reason as it is decided now
                if row["outcome"] != "written" and _refusal_reason(row) == "devmodeResidue":
                    row["reason"] = "devmodeResidue"
                    row["problems"] = [p for p in row["problems"]
                                       if p not in ("refused-validationFailed", "audit-residue")]
            entries = [e for e in entries if any((r["corpus"], r["file"]) == (e["corpus"], e["file"]) for r in rows)]
        for index, entry in enumerate([] if args.from_rows else entries):
            extra = entry["corpus"] == "extra"
            source = entry["file"] if extra else os.path.join(args.corpus_dir, entry["corpus"], entry["file"])
            row = anonymize_book(entry, source, binary, scratch, key_file, args.timeout, args.scrub_opaque)
            if extra:
                row["file"] = os.path.basename(entry["file"])
                print(f"  extra {row['file']}: {row['outcome']} {row['size'] / (1 << 20):.0f} MB "
                      f"{row['seconds']:.1f} s, peak {row['rss'] / (1 << 20):.0f} MB", flush=True)
            rows.append(row)
            if row["problems"]:
                label = entry["file"] if entry["corpus"] == "public" else os.path.splitext(row["file"])[0]
                print(f"  FAIL {entry['corpus']}/{label}: {', '.join(row['problems'])}", flush=True)
            elif (index + 1) % 50 == 0:
                print(f"  {index + 1}/{len(entries)}", flush=True)
        if args.rows and not args.from_rows:
            atomic_write(args.rows, "".join(json.dumps(row, sort_keys=True) + "\n" for row in rows))
        summary = anonymize_summary([row for row in rows if row["corpus"] in CORPORA])
        summary["extra"] = [{"file": row["file"], "outcome": row["outcome"], "megabytes": round(row["size"] / (1 << 20)),
                             "seconds": row["seconds"], "rssMB": round(row["rss"] / (1 << 20)),
                             "problems": row["problems"]} for row in rows if row["corpus"] == "extra"]
        summary["scrubOpaque"] = args.scrub_opaque
        summary["minutes"] = round((time.perf_counter() - started) / 60, 1)
        summary["commit"] = git_commit()
        text = json.dumps(summary, ensure_ascii=False, indent=1, sort_keys=True)
        leaked = anonymize_leaks(text, [e for e in entries if e["corpus"] in CORPORA], args.corpus_dir)
        summary["leakedWords"] = len(leaked)
        text = json.dumps(summary, ensure_ascii=False, indent=1, sort_keys=True)
        if leaked:
            print(f"anonymize: {len(leaked)} words of private values in the summary; it is not printed")
        else:
            print(text)
            if args.summary:
                atomic_write(args.summary, text + "\n")
        failed = bool(leaked) or any(row["problems"] for row in rows)
        devmode = sum(1 for row in rows if row.get("reason") == "devmodeResidue")
        if devmode:
            print(f"anonymize: {devmode} books refused for words in a DEVMODE (devmodeResidue), counted apart")
        print("anonymize: " + ("FAILED" if failed else "ok"))
        return 1 if failed else 0
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


# MARK: gate-0.2, roundtrip and noop (task 2.9, Q-02; task 2.8, V-01/V-02)

GATE_02 = "gate-0.2"
GATE_02_SIZE = 100
ALL_CONFIRMATIONS = "signedPackage,iterativeCalculation,printerSettingsReset"
# The relationship types whose targets 0.2 may delete: PKG-003 (calcChain), META-001 (printerSettings, thumbnail).
DELETABLE_TYPES = ("/calcChain", "/printerSettings", "/metadata/thumbnail")
WRITTEN_OUTCOMES = ("written", "nothingToOptimize")
# Exit codes of `xlopt optimize` that are an answer, not a failure: done, rejected, may not be written.
OPTIMIZE_ANSWERS = {0, 2, 4}
TOKEN = re.compile(rb"<[^>]*>|[^<]+")


def _records(path):
    """The ZIP entries in order: name -> (method, crc, compressed, uncompressed, data offset). zipfile reads the
    central directory; the data offset comes from the local header (its own name and extra lengths)."""
    import zipfile
    with zipfile.ZipFile(path) as archive:
        infos = archive.infolist()
    order, result = [], {}
    with open(path, "rb") as handle:
        for info in infos:
            handle.seek(info.header_offset)
            header = handle.read(30)
            if header[:4] != b"PK\x03\x04":
                raise ValueError("local header without signature")
            offset = info.header_offset + 30 + _u16(header, 26) + _u16(header, 28)
            order.append(info.filename)
            result[info.filename] = (info.compress_type, info.CRC, info.compress_size, info.file_size, offset)
    return order, result


def _raw_digest(handle, offset, length):
    digest = hashlib.sha256()
    handle.seek(offset)
    while length > 0:
        block = handle.read(min(length, 1 << 20))
        if not block:
            break
        digest.update(block)
        length -= len(block)
    return digest.digest()


def _content_digest(archive, name):
    """SHA-256 of the uncompressed content; zipfile checks the CRC at the end of the stream."""
    digest = hashlib.sha256()
    with archive.open(name) as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
    return digest.digest()


def _common_prefix(a, b):
    n, i, step = min(len(a), len(b)), 0, 1 << 16
    va, vb = memoryview(a), memoryview(b)
    while i + step <= n and va[i:i + step] == vb[i:i + step]:
        i += step
    while i < n and a[i] == b[i]:
        i += 1
    return i


def _common_suffix(a, b, limit):
    va, vb, la, lb, i, step = memoryview(a), memoryview(b), len(a), len(b), 0, 1 << 16
    while i + step <= limit and va[la - i - step:la - i] == vb[lb - i - step:lb - i]:
        i += step
    while i < limit and a[la - 1 - i] == b[lb - 1 - i]:
        i += 1
    return i


def _window_tokens(before, after):
    """The tokens (tags and text runs) of the region where two XML texts differ, widened to whole tags."""
    p = _common_prefix(before, after)
    s = _common_suffix(before, after, min(len(before), len(after)) - p)
    lo = max(before.rfind(b"<", 0, p + 1), 0)
    end_b, end_a = len(before) - s, len(after) - s
    close = before.find(b">", max(end_b - 1, lo))
    hi_b = len(before) if close < 0 else close + 1
    hi_a = end_a + (hi_b - end_b)
    return TOKEN.findall(before[lo:hi_b]), TOKEN.findall(after[lo:hi_a])


def _attributes(tag):
    return dict(re.findall(rb'([\w.:\-]+)\s*=\s*["\']([^"\']*)["\']', tag))


def _strip_relationship_ids(tag, ids):
    """A start tag without the attributes of a namespace prefix whose value is one of `ids` (META-001 removes the
    r:id of pageSetup that points to the deleted printer settings)."""
    pattern = rb'\s+[\w.\-]+:[\w.\-]+\s*=\s*(["\'])(%s)\1' % b"|".join(re.escape(i) for i in sorted(ids))
    return re.sub(pattern, b"", tag) if ids else tag


def check_edit(name, before, after, deleted, removed_ids, kept_extensions):
    """Is `after` the part `before` with only what the operations of 0.2 remove? Returns a reason or None.
    `deleted`: lower-case part names gone from the package; `removed_ids`: Ids of relationships of this part's own
    .rels whose targets are gone (for a sheet) or, for a .rels part, the Ids it must lose."""
    import difflib
    if before[:2] in (b"\xff\xfe", b"\xfe\xff") or (len(before) > 1 and 0 in before[:2]):
        return "utf16Unchecked"
    old, new = _window_tokens(before, after)
    lower = name.lower()
    for op, i1, i2, j1, j2 in difflib.SequenceMatcher(None, old, new, autojunk=False).get_opcodes():
        if op == "equal":
            continue
        if op == "delete":
            for token in old[i1:i2]:
                if not token.strip():
                    continue
                attributes = _attributes(token)
                if lower == "[content_types].xml":
                    if re.match(rb"<(\w+:)?Override\b", token):
                        if attributes.get(b"PartName", b"").decode("utf-8", "replace").lstrip("/").lower() in deleted:
                            continue
                    elif re.match(rb"<(\w+:)?Default\b", token):
                        if attributes.get(b"Extension", b"").decode("utf-8", "replace").lower() not in kept_extensions:
                            continue
                    return "contentTypesOtherDeletion"
                if lower.endswith(".rels"):
                    if re.match(rb"<(\w+:)?Relationship\b", token) and attributes.get(b"Id", b"").decode() in removed_ids:
                        continue
                    return "relsOtherDeletion"
                return "otherDeletion"
            continue
        if op == "replace" and i2 - i1 == j2 - j1:
            for a, b in zip(old[i1:i2], new[j1:j2]):
                if a == b:
                    continue
                if not removed_ids or _strip_relationship_ids(a, {i.encode() for i in removed_ids}) != b:
                    return "otherChange"
            continue
        if op == "replace":  # deletions next to a changed tag: whitespace collapsing into one token
            if all(not t.strip() for t in old[i1:i2]) and all(not t.strip() for t in new[j1:j2]):
                continue
        return "otherChange" if op == "replace" else "insertion"
    return None


def _source_relationships(names, archive):
    """Every relationship of every .rels part: rels part -> [(Id, Type, resolved target, lower case)]."""
    import posixpath
    result = {}
    for rels in names:
        if not rels.lower().endswith(".rels"):
            continue
        folder = posixpath.dirname(posixpath.dirname(rels))
        try:
            text = archive.read(rels).decode("utf-8", errors="replace")
        except Exception:  # noqa: BLE001 — a damaged part is Preflight's business
            continue
        rows = []
        for match in re.finditer(r"<(?:\w+:)?Relationship\b([^>]*)>", text):
            attributes = dict(re.findall(r'(\w+)\s*=\s*["\']([^"\']*)["\']', match.group(1)))
            target = attributes.get("Target", "")
            if attributes.get("TargetMode") == "External":
                continue
            resolved = posixpath.normpath(target.lstrip("/") if target.startswith("/") else posixpath.join(folder, target))
            rows.append((attributes.get("Id", ""), attributes.get("Type", ""), resolved.lower()))
        result[rels] = rows
    return result


def _owner_of(rels):
    """The part a .rels part belongs to: `xl/worksheets/_rels/sheet1.xml.rels` -> `xl/worksheets/sheet1.xml`."""
    import posixpath
    folder = posixpath.dirname(posixpath.dirname(rels))
    base = posixpath.basename(rels)[:-len(".rels")]
    return posixpath.join(folder, base) if folder else base


def _is_sheet(name):
    lower = name.lower()
    return bool(re.match(r"xl/(worksheets|chartsheets|dialogsheets|macrosheets)/[^/]+\.(xml|bin)$", lower))


def compare_packages(source, result, report_parts=None, noop=False):
    """Independent comparison of a result with its source, part by part (V-01): what is gone, what changed and how.
    `report_parts`: the `parts` of the optimization report (name -> kind), cross-checked with what is found.
    Returns {"problems": [codes], "stats": {...}}; part names appear only folded by `_part_kind`."""
    import zipfile
    problems, stats = [], {"parts": 0, "rawIdentical": 0, "contentIdentical": 0, "edited": 0, "deleted": 0,
                           "sheets": 0, "sheetsRaw": 0, "sheetsContent": 0, "sheetsEdited": 0}
    edits = {}

    def problem(code, part=None):
        problems.append(code if part is None else f"{code}:{_part_kind('/' + part)}")

    s_order, s_rec = _records(source)
    r_order, r_rec = _records(result)
    lower_source = {name.lower(): name for name in s_order}
    gone = [name for name in s_order if name not in r_rec]
    new = [name for name in r_order if name not in s_rec]
    for name in new:
        problem("addedPart", name)
    if [n for n in s_order if n in r_rec] != r_order:
        problem("orderChanged")
    with zipfile.ZipFile(source) as s_zip, zipfile.ZipFile(result) as r_zip, \
            open(source, "rb") as s_file, open(result, "rb") as r_file:
        relationships = _source_relationships(s_order, s_zip) if gone or not noop else {}
        deletable = {target for rows in relationships.values() for _, kind, target in rows
                     if kind.endswith(DELETABLE_TYPES)}
        deleted = {name.lower() for name in gone}
        thumbnails = {target for rows in relationships.values() for _, kind, target in rows
                      if kind.endswith("/metadata/thumbnail")}
        stats["deletedThumbnails"] = sum(1 for name in gone if name.lower() in thumbnails)
        for name in gone:
            stats["deleted"] += 1
            if noop:
                problem("deletedPart", name)
            elif name.lower() not in deletable and not (name.lower().endswith(".rels") and all(
                    target in deleted for _, _, target in relationships.get(name, []))):
                problem("deletedUnexpected", name)
            if report_parts is not None and report_parts.get(name) != "deleted":
                problem("deletedNotReported", name)
        removed_ids = {rels: {rid for rid, _, target in rows if target in deleted}
                       for rels, rows in relationships.items()}
        kept_extensions = {name.rsplit(".", 1)[-1].lower() for name in r_order if "." in name.rsplit("/", 1)[-1]}
        owners_ids = {_owner_of(rels): ids for rels, ids in removed_ids.items() if ids}
        for name in r_order:
            if name not in s_rec:
                continue
            stats["parts"] += 1
            sheet = _is_sheet(name)
            stats["sheets"] += sheet
            s_method, s_crc, s_size, s_usize, s_offset = s_rec[name]
            r_method, r_crc, r_size, r_usize, r_offset = r_rec[name]
            kind = (report_parts or {}).get(name)
            raw_same = (s_method, s_crc, s_size, s_usize) == (r_method, r_crc, r_size, r_usize) and \
                _raw_digest(s_file, s_offset, s_size) == _raw_digest(r_file, r_offset, r_size)
            if raw_same:
                stats["rawIdentical"] += 1
                stats["sheetsRaw"] += sheet
                if kind in ("recompressed", "edited"):
                    problem(f"reported-{kind}-butRaw", name)
                continue
            if noop:
                problem("rawDiffers", name)
                continue
            if kind is None or kind == "notSmaller":
                problem("untouchedChanged", name)
            content_same = (s_crc, s_usize) == (r_crc, r_usize) and \
                _content_digest(s_zip, name) == _content_digest(r_zip, name)
            if content_same:
                stats["contentIdentical"] += 1
                stats["sheetsContent"] += sheet
                if kind == "recompressed" and r_size >= s_size:
                    problem("recompressedNotSmaller", name)
                if kind == "edited":
                    problem("editedButSame", name)
                continue
            stats["edited"] += 1
            stats["sheetsEdited"] += sheet
            if kind != "edited":
                problem("contentChangedNotReported", name)
            ids = removed_ids.get(name, set()) if name.lower().endswith(".rels") else owners_ids.get(name, set())
            if name.lower() != "[content_types].xml" and not ids:
                problem("editedWithoutDeletion", name)
                continue
            if name.lower().endswith(".bin"):
                problem("editedBinary", name)
                continue
            reason = check_edit(name, s_zip.read(name), r_zip.read(name), deleted, ids, kept_extensions)
            if reason:
                problem(f"edit-{reason}", name)
            edits[_part_kind("/" + name)] = edits.get(_part_kind("/" + name), 0) + 1
        for name, kind in (report_parts or {}).items():
            if kind == "deleted" and name in r_rec:
                problem("reportedDeletedButPresent", name)
            if name not in s_rec and name.lower() not in lower_source:
                problem("reportedUnknownPart")
    stats["edits"] = edits
    stats["fileIdentical"] = sha256_of(source) == sha256_of(result)
    return {"problems": problems, "stats": stats}


def _analyze_difference(before, after, deleted_count, thumbnails=0):
    """`xlopt analyze` of the source and of the result, by meaning: only what the operations must change may move.
    Returns a list of codes of unexpected differences."""
    if before is None or after is None:
        return ["analyzeMissing"]
    old, new = meaning(before), meaning(after)
    found = []
    if old["verdict"] != new["verdict"] or old["format"] != new["format"]:
        found.append("verdict")
    if old["status"] != new["status"]:
        found.append("moduleStatus")
    for code in sorted(set(old["codes"]) | set(new["codes"])):
        if old["codes"].get(code, 0) != new["codes"].get(code, 0) and code not in ROUNDTRIP_CODES_MAY_CHANGE:
            found.append(f"code:{code}")
    for module in sorted(set(old["numbers"]) | set(new["numbers"])):
        a, b = old["numbers"].get(module, {}), new["numbers"].get(module, {})
        for key in sorted(set(a) | set(b)):
            if key.startswith("footprint.") or key == "fileSize" or a.get(key) == b.get(key):
                continue
            if module == "A-01" and key.startswith("partCount.") and (b.get(key) or 0) < (a.get(key) or 0):
                continue  # checked as a whole below
            if module == "A-03" and key == "images" and (a.get(key) or 0) - (b.get(key) or 0) == thumbnails:
                continue  # A-03 counts the thumbnail META-001 deletes as a picture
            found.append(f"number:{module}.{key}")
        if module == "A-01":
            lost = sum(v for k, v in a.items() if k.startswith("partCount.")) - \
                sum(v for k, v in b.items() if k.startswith("partCount."))
            if lost != deleted_count:
                found.append("partCountTotal")
    return found


# Finding codes of `analyze` that may differ after an optimization, each with its reason. Empty: on both corpora
# (21.12.2026) no code moved; the one allowed number is A-03.images minus the deleted thumbnails (above).
ROUNDTRIP_CODES_MAY_CHANGE = set()


def _binary(args):
    if args.xlopt:
        return args.xlopt
    if not args.no_build:
        build = subprocess.run(["swift", "build", "-c", "release", "--product", "xlopt"], cwd=REPO,
                               capture_output=True, text=True)
        if build.returncode != 0:
            sys.exit("`swift build -c release --product xlopt` failed:\n" + build.stderr[-2000:])
    return os.path.join(REPO, ".build", "release", "xlopt")


def roundtrip_book(entry, source, binary, scratch, timeout):
    """`xlopt optimize` with every LOW and every MEDIUM operation (all confirmations) as a process; the copy then
    looked at independently and deleted. A row of codes and numbers."""
    work = tempfile.mkdtemp(dir=scratch)
    try:
        extension = os.path.splitext(source)[1]
        target, report_path = os.path.join(work, "result" + extension), os.path.join(work, "report.json")
        row = {"corpus": entry["corpus"], "file": entry["file"], "gate": entry.get("gate", False),
               "size": os.path.getsize(source), "problems": []}
        run = spawn([binary, "optimize", source, "--out", target, "--confirm", ALL_CONFIRMATIONS, "--format", "json",
                     "--report", report_path, "--lang", "en"], os.path.join(work, "stdout"), timeout)
        row.update({"exit": run["exit"], "signal": run["signal"], "seconds": run["seconds"], "rss": run["rss"],
                    "timeout": run["timeout"]})
        report = None
        if os.path.isfile(report_path):
            try:
                with open(report_path, encoding="utf-8") as handle:
                    report = json.load(handle)
            except ValueError:
                row["problems"].append("reportNotJSON")
        if run["timeout"] or run["signal"] or run["exit"] not in OPTIMIZE_ANSWERS:
            row["problems"].append(f"exit-{run['exit'] if run['exit'] is not None else 'signal'}")
        row["outcome"] = (report or {}).get("outcome")
        policy = (report or {}).get("policy") or {}
        row["blockers"] = policy.get("writeBlockers") or []
        row["selected"] = (report or {}).get("selected") or []
        row["offered"] = [o.get("id") for o in (report or {}).get("opportunities") or []]
        if row["outcome"] == "written":
            if not os.path.isfile(target):
                row["problems"].append("writtenButNoFile")
                return row
            row["l1Passed"] = ((report.get("l1") or {}).get("passed")) is True
            if not row["l1Passed"]:
                row["problems"].append("l1")
            row["resultSize"] = os.path.getsize(target)
            row["resultSha"] = sha256_of(target)
            if row["resultSize"] != (report.get("sizes") or {}).get("after"):
                row["problems"].append("sizeNotAsReported")
            if row["resultSize"] >= row["size"]:
                row["problems"].append("notSmaller")
            if report.get("sourceSHA256") != sha256_of(source):
                row["problems"].append("sourceShaDiffers")
            parts = {p["part"].lstrip("/"): p["kind"] for p in report.get("parts") or []}
            row["partKinds"] = {}
            for kind in parts.values():
                row["partKinds"][kind] = row["partKinds"].get(kind, 0) + 1
            try:
                compared = compare_packages(source, target, report_parts=parts)
            except Exception as error:  # noqa: BLE001 — a result zipfile cannot read is a failure
                compared = {"problems": [f"compareFailed-{type(error).__name__}"], "stats": {}}
            row["problems"] += compared["problems"]
            row["stats"] = compared["stats"]
            before = _analyze_json(binary, source, os.path.join(work, "a0.json"), timeout)
            after = _analyze_json(binary, target, os.path.join(work, "a1.json"), timeout)
            row["analyzeDiff"] = _analyze_difference(before, after, compared["stats"].get("deleted", 0),
                                                     compared["stats"].get("deletedThumbnails", 0))
            row["problems"] += [f"analyze-{d}" for d in row["analyzeDiff"]]
            again = spawn([binary, "optimize", target, "--dry-run", "--confirm", ALL_CONFIRMATIONS, "--format", "json"],
                          os.path.join(work, "again.json"), timeout)
            try:
                with open(os.path.join(work, "again.json"), encoding="utf-8") as handle:
                    second = json.load(handle)
                row["again"] = {"exit": again["exit"], "outcome": second.get("outcome"),
                                "saves": sorted(o["id"] for o in second.get("opportunities") or []
                                                if o.get("verdict") == "saves")}
            except (OSError, ValueError):
                row["again"] = {"exit": again["exit"], "outcome": None, "saves": []}
            if row["again"]["exit"] != 0 or row["again"]["outcome"] not in ("nothingToOptimize", "dryRun"):
                row["problems"].append("againFailed")
        elif os.path.exists(target):
            row["problems"].append("fileWithoutWritten")
        return row
    finally:
        shutil.rmtree(work, ignore_errors=True)


def _compare_rows(rows, previous_path, key="resultSha"):
    """Two runs on the same inputs: the books whose outcome or result differs (determinism)."""
    with open(previous_path, encoding="utf-8") as handle:
        previous = {(r["corpus"], r["file"]): r for r in (json.loads(line) for line in handle if line.strip())}
    compared, differing = 0, []
    for row in rows:
        old = previous.get((row["corpus"], row["file"]))
        if old is None:
            continue
        compared += 1
        fields = ("outcome", "exit", key) if "outcome" in row else ("status", key)
        if any(old.get(f) != row.get(f) for f in fields):
            differing.append(book_name(row["corpus"], row["file"]))
    return {"compared": compared, "differing": differing}


def _summary_by_corpus(rows, gate_name, outcome_key):
    summary = {}
    for corpus in CORPORA:
        mine = [row for row in rows if row["corpus"] == corpus]
        if not mine:
            continue
        part = {"books": len(mine), "gateBooks": sum(1 for row in mine if row.get("gate")), "outcomes": {},
                "problems": {}, "failedBooks": [], "blockers": {}, "stats": {}, "edits": {}}
        for row in mine:
            outcome = row.get(outcome_key) or f"exit-{row.get('exit')}"
            part["outcomes"][outcome] = part["outcomes"].get(outcome, 0) + 1
            for blocker in row.get("blockers") or []:
                part["blockers"][blocker] = part["blockers"].get(blocker, 0) + 1
            for code in row["problems"]:
                part["problems"][code] = part["problems"].get(code, 0) + 1
            if row["problems"]:
                part["failedBooks"].append(book_name(corpus, row["file"]))
            for key, value in (row.get("stats") or {}).items():
                if isinstance(value, bool):
                    part["stats"][key] = part["stats"].get(key, 0) + int(value)
                elif isinstance(value, int):
                    part["stats"][key] = part["stats"].get(key, 0) + value
            for kind, count in ((row.get("stats") or {}).get("edits") or {}).items():
                part["edits"][kind] = part["edits"].get(kind, 0) + count
        written = [row for row in mine if row.get("resultSize") is not None]
        part["written"] = len(written)
        part["sourceBytes"] = sum(row["size"] for row in written)
        part["resultBytes"] = sum(row["resultSize"] for row in written)
        if gate_name:
            part["gateWritten"] = sum(1 for row in written if row.get("gate"))
        part["seconds"] = round(sum(row.get("seconds", 0) for row in mine), 1)
        summary[corpus] = part
    return summary


def _finish(name, args, rows, entries, summary, started):
    if args.rows:
        atomic_write(args.rows, "".join(json.dumps(row, sort_keys=True) + "\n" for row in rows))
    if args.compare:
        summary["determinism"] = _compare_rows(rows, args.compare)
    summary["minutes"] = round((time.perf_counter() - started) / 60, 1)
    summary["commit"] = git_commit()
    summary["gate"] = args.gate
    text = json.dumps(summary, ensure_ascii=False, indent=1, sort_keys=True)
    # `c030` is the neutral name of a book, and a cell of another one
    own = {os.path.splitext(e["file"])[0].lower() for e in entries if e["corpus"] == "private"}
    leaked = anonymize_leaks(text, [e for e in entries if e["corpus"] in CORPORA], args.corpus_dir) - own
    summary["leakedWords"] = len(leaked)
    text = json.dumps(summary, ensure_ascii=False, indent=1, sort_keys=True)
    if leaked:
        print(f"{name}: {len(leaked)} words of private values in the summary; it is not printed")
    else:
        print(text)
        if args.summary:
            atomic_write(args.summary, text + "\n")
    failed = bool(leaked) or any(row["problems"] for row in rows) or \
        bool((summary.get("determinism") or {}).get("differing"))
    if args.gate:  # every book of the gate set is written
        failed |= any(row.get("gate") and row.get("resultSize") is None for row in rows)
    print(f"{name}: " + ("FAILED" if failed else "ok"))
    return 1 if failed else 0


def roundtrip_command(args):
    """`xlopt optimize` (every LOW, every MEDIUM with --confirm) on every selected book, the copy compared with
    the source independently: L1 of the report, parts gone, raw and content identity, edits, `analyze` before and
    after, a second dry run of the result. Aggregates only; `--rows` keeps codes and numbers per book."""
    manifests = {corpus: load_manifest(args.corpus_dir, corpus) for corpus in CORPORA}
    entries = select(args, manifests)
    if not entries:
        sys.exit("roundtrip: no books selected")
    binary = _binary(args)
    scratch = tempfile.mkdtemp(prefix="xlopt-roundtrip-")
    started = time.perf_counter()
    try:
        print(f"roundtrip: {len(entries)} books", flush=True)
        rows = []
        for index, entry in enumerate(entries):
            source = os.path.join(args.corpus_dir, entry["corpus"], entry["file"])
            if entry["sha256"] and sha256_of(source) != entry["sha256"]:
                sys.exit(f"roundtrip: {entry['corpus']}/{book_name(entry['corpus'], entry['file'])}: SHA-256 differs")
            row = roundtrip_book(entry, source, binary, scratch, args.timeout)
            rows.append(row)
            if row["problems"]:
                print(f"  FAIL {entry['corpus']}/{book_name(entry['corpus'], entry['file'])}: "
                      f"{', '.join(sorted(set(row['problems'])))}", flush=True)
            elif (index + 1) % 25 == 0:
                print(f"  {index + 1}/{len(entries)}", flush=True)
        summary = _summary_by_corpus(rows, args.gate, "outcome")
        for corpus in CORPORA:
            if corpus in summary:
                again = {}
                for row in rows:
                    if row["corpus"] == corpus and row.get("again"):
                        key = row["again"]["outcome"] + ("+" + ",".join(row["again"]["saves"]) if row["again"]["saves"] else "")
                        again[key] = again.get(key, 0) + 1
                summary[corpus]["again"] = again
        return _finish("roundtrip", args, rows, entries, summary, started)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def noop_command(args):
    """The no-op round trip (V-01): Execution with an empty plan through `NoopCorpusTests`, then every result
    compared with its source part by part (names, order, method, CRC, sizes, raw compressed bytes)."""
    manifests = {corpus: load_manifest(args.corpus_dir, corpus) for corpus in CORPORA}
    entries = select(args, manifests)
    if not entries:
        sys.exit("noop: no books selected")
    scratch = tempfile.mkdtemp(prefix="xlopt-noop-")
    started = time.perf_counter()
    try:
        listing = os.path.join(scratch, "books.tsv")
        with open(listing, "w", encoding="utf-8") as handle:
            for entry in entries:
                handle.write(f"{entry['corpus']}\t{os.path.join(args.corpus_dir, entry['corpus'], entry['file'])}"
                             f"\t{entry['file']}\n")
        report = os.path.join(scratch, "report.jsonl")
        environment = dict(os.environ)
        environment.update({"XLOPT_NOOP_LIST": listing, "XLOPT_NOOP_OUT": os.path.join(scratch, "out"),
                            "XLOPT_NOOP_REPORT": report})
        command = [os.path.join(TOOLS, "test.sh"), "--filter", "NoopCorpusTests"]
        if args.release:
            command += ["-c", "release", "-Xswiftc", "-enable-testing"]
        print(f"noop: {len(entries)} books, {' '.join(command[1:])}", flush=True)
        log = os.path.join(scratch, "swift.log")
        with open(log, "wb") as handle:
            code = subprocess.run(command, cwd=REPO, env=environment, stdout=handle, stderr=subprocess.STDOUT).returncode
        rows = []
        if os.path.isfile(report):
            with open(report, encoding="utf-8") as handle:
                rows = [json.loads(line) for line in handle if line.strip()]
        if len(rows) != len(entries):
            with open(log, encoding="utf-8", errors="replace") as handle:
                tail = handle.read()[-3000:]
            print(f"noop: {len(rows)} of {len(entries)} rows, swift exit {code}\n{tail}")
            return 1
        gate = {(e["corpus"], e["file"]) for e in entries if e.get("gate")}
        for row in rows:
            row["gate"] = (row["corpus"], row["file"]) in gate
            row["problems"] = []
            row["size"] = os.path.getsize(os.path.join(args.corpus_dir, row["corpus"], row["file"]))
            if row["status"] in ("planRefused", "executionRefused"):
                row["problems"].append(f"{row['status']}-{row.get('reason')}")
            result = row.pop("result", None)
            if row["status"] != "written":
                continue
            if not row.get("l1Passed"):
                row["problems"].append("l1")
            row["resultSize"] = os.path.getsize(result)
            row["resultSha"] = sha256_of(result)
            try:
                compared = compare_packages(os.path.join(args.corpus_dir, row["corpus"], row["file"]), result, noop=True)
            except Exception as error:  # noqa: BLE001
                compared = {"problems": [f"compareFailed-{type(error).__name__}"], "stats": {}}
            os.remove(result)
            row["problems"] += compared["problems"]
            row["stats"] = compared["stats"]
            if row["problems"]:
                print(f"  FAIL {row['corpus']}/{book_name(row['corpus'], row['file'])}: "
                      f"{', '.join(sorted(set(row['problems'])))}", flush=True)
        summary = _summary_by_corpus(rows, args.gate, "status")
        summary["swiftExit"] = code
        if code != 0:
            rows.append({"corpus": "swift", "file": "-", "problems": [f"swiftExit-{code}"]})
        return _finish("noop", args, rows, entries, summary, started)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def gate02_command(args):
    """The set `gate-0.2` (Q-02, 100 books) from the rows of a full `roundtrip` run: every private book written
    there, then public books written there up to 100 — first those of `gate-0.1`, then one per feature in turns
    (largest first), then the largest. Only names, SHA-256 and the features go into gates.json."""
    with open(args.from_rows, encoding="utf-8") as handle:
        rows = [json.loads(line) for line in handle if line.strip()]
    manifests = {corpus: load_manifest(args.corpus_dir, corpus) for corpus in CORPORA}
    with open(os.path.join(args.corpus_dir, "gates.json"), encoding="utf-8") as handle:
        gates = json.load(handle)
    old_gate = {(e["corpus"], e["file"]) for e in gates.get(GATE, [])}
    written = [row for row in rows if row.get("outcome") == "written" and not row["problems"]]
    private = sorted((row for row in written if row["corpus"] == "private"), key=lambda r: r["file"])
    public = [row for row in written if row["corpus"] == "public"]

    def features(row):
        manifest = manifests[row["corpus"]][row["file"]]
        found = [f for f, test in CHECKABLE.items() if test(manifest)]
        found += [f"op:{op}" for op in row.get("selected") or []]
        found += ["writer:" + row["file"].split("/")[0]] if row["corpus"] == "public" else []
        found += ["xlsm"] if row["file"].lower().endswith(".xlsm") else []
        found += ["customxml"] if (manifest.get("customxml") or 0) > 0 else []
        found += ["external-links"] if (manifest.get("nlinks") or 0) > 0 else []
        return sorted(set(found))

    room = GATE_02_SIZE - len(private)
    if room < 0:
        sys.exit(f"gate: {len(private)} private books are writable, more than {GATE_02_SIZE}")
    chosen = [row for row in sorted(public, key=lambda r: r["file"]) if ("public", row["file"]) in old_gate][:room]
    pool = sorted((r for r in public if r not in chosen), key=lambda r: (-r["size"], r["file"]))
    wanted = sorted({f for row in pool for f in features(row)})
    while len(chosen) < room and pool:
        added = False
        for feature in wanted:
            if len(chosen) >= room:
                break
            have = sum(1 for row in chosen if feature in features(row))
            if have >= 2:
                continue
            pick = next((row for row in pool if feature in features(row)), None)
            if pick:
                chosen.append(pick)
                pool.remove(pick)
                added = True
        if not added:
            chosen += pool[:room - len(chosen)]
            break
    entries = []
    for row in private + chosen:
        path = os.path.join(args.corpus_dir, row["corpus"], row["file"])
        digest = sha256_of(path)
        if digest != manifests[row["corpus"]][row["file"]]["sha256"]:
            sys.exit(f"gate: {row['corpus']}/{book_name(row['corpus'], row['file'])}: SHA-256 differs from the manifest")
        entries.append({"corpus": row["corpus"], "file": row["file"], "sha256": digest, "covers": features(row)})
    gates[GATE_02] = entries
    atomic_write(os.path.join(args.corpus_dir, "gates.json"),
                 json.dumps(gates, ensure_ascii=False, indent=1, sort_keys=True) + "\n")
    coverage = {}
    for entry in entries:
        for feature in entry["covers"]:
            coverage.setdefault(feature, [0, 0])[entry["corpus"] == "public"] += 1
    print(f"{GATE_02}: {len(entries)} books ({len(private)} private + {len(chosen)} public)")
    print("feature                          private  public")
    for feature in sorted(coverage):
        print(f"{feature:<32} {coverage[feature][0]:>7}  {coverage[feature][1]:>6}")
    return 0 if len(entries) == GATE_02_SIZE else 1



# MARK: check04 and gate04 (release 0.4: names and links; design 4.2, T22)

GATE_04 = "gate-0.4"
GATE_04_SIZE = 200
CONFIRMATIONS_04 = ("signedPackage", "iterativeCalculation", "printerSettingsReset", "usedRangeChange",
                    "futureInputFormat", "blankSheetFormats", "conditionalFormatMerge", "definedNameRemoval",
                    "externalLinkRemoval", "plainNameRemoval")
# What is taken: the confirmations and the groups of names the reference deletes. `ticked` is what the app ticks first.
SELECTIONS_04 = {"all": (CONFIRMATIONS_04, ("broken", "external", "ordinary", "hidden")),
                 "ticked": (CONFIRMATIONS_04[:-1], ("broken", "external"))}
OUTCOMES_04 = {"written": "written", "dryRun": "written", "nothingToOptimize": "nothing", "blocked": "blocked",
               "rejected": "rejected"}
RSS_OVER_03 = 40 << 20  # design 4.2, section 8: not more than that over 0.3
LIST_HASH = re.compile(r"\b[0-9a-f]{16}\b")  # an address in `--removed-list`: its key is another one in every run


def reference_copy(path, groups, removed=None):
    """The copy the reference makes of a book: names and links (name001_measure), then PKG-003 and META-001
    (pkg_reference); the rules of the sheets are not in it. `removed`: the numbers of names and links to take out
    instead of what the reference would choose. Runs in a process of its own; returns numbers and digests of parts."""
    for folder in (TOOLS, os.path.join(TOOLS, "fixtures")):
        if folder not in sys.path:
            sys.path.insert(0, folder)
    import name001_measure as N
    import pkg_reference as P
    started = time.perf_counter()
    work = tempfile.mkdtemp(prefix="xlopt-reference-")
    try:
        result, finished = {}, os.path.join(work, "copy")
        package = P.Package(path)
        plan = {"names": [], "links": [], "warnings": [], "blockers": []}
        if not package.is_xlsb():
            plan = N.plan(path, groups)
            book = N.Book(package)
            number = {(n.scope, n.name): i for i, n in enumerate(book.names, 1)}
            result["names"] = sorted(number[(n["sheet"], n["name"])] for n in plan["names"])
            if removed:
                plan["names"] = [{"name": n.name, "sheet": n.scope} for i, n in enumerate(book.names, 1)
                                 if i in removed["names"]]
                plan["links"] = removed["links"]
                left = [i for i in range(1, len(book.order) + 1) if i not in removed["links"]]
                plan["renumber"] = {i: k for k, i in enumerate(left, 1) if i != k}
        result.setdefault("names", [])
        result.update(links=sorted(plan["links"]), warnings=plan["warnings"], blockers=plan["blockers"])
        named = path
        if plan["names"] or plan["links"]:
            named = os.path.join(work, "named")
            with open(named, "wb") as handle:
                handle.write(N.apply(path, plan))
        with open(finished, "wb") as handle:
            handle.write(P.apply(named, P.plan(named, ops=("PKG-003", "META-001"))))
        import zipfile
        with zipfile.ZipFile(finished) as archive:
            result["parts"] = {name: _content_digest(archive, name).hex() for name in archive.namelist()}
        result["seconds"] = round(time.perf_counter() - started, 1)
        return result
    except Exception as error:  # noqa: BLE001 - the reference is not a product: a book it cannot read is a row
        return {"error": type(error).__name__}
    finally:
        shutil.rmtree(work, ignore_errors=True)


def read_removed_list(path):
    """`--removed-list`: the numbers of the names and links, and the rows without the hashes of addresses. The rows are
    private data of the book: compared, never printed."""
    with open(path, encoding="utf-8", newline="") as handle:
        rows = [line.split("\t") for line in handle.read().split("\n")[1:] if line]
    return {"names": sorted(int(row[1]) for row in rows if row[0] == "name"),
            "links": sorted(int(row[1]) for row in rows if row[0] == "link"),
            "rows": [[*row[:8], *(LIST_HASH.sub("", field) for field in row[8:])] for row in rows]}


def compare_with_reference(source, target, wanted, report_parts, skipped):
    """Every part of a copy against the reference, by content; `skipped`: the parts a rule of the sheets edited. And
    against the source: a part the report does not call edited or recompressed is the same bytes in the archive."""
    import zipfile
    problems, compared = [], 0
    s_rec, r_rec = _records(source)[1], _records(target)[1]
    for name in sorted(set(wanted) ^ set(r_rec)):
        problems.append(f"{'partMissing' if name in wanted else 'partLeft'}:{_part_kind('/' + name)}")
    with zipfile.ZipFile(target) as archive, open(source, "rb") as s_file, open(target, "rb") as r_file:
        for name in sorted(set(wanted) & set(r_rec)):
            if name not in skipped:
                compared += 1
                if _content_digest(archive, name).hex() != wanted[name]:
                    problems.append(f"partDiffers:{_part_kind('/' + name)}")
            if report_parts.get(name) in ("edited", "recompressed") or name not in s_rec:
                continue
            old, new = s_rec[name], r_rec[name]
            if old[:4] != new[:4] or _raw_digest(s_file, old[4], old[2]) != _raw_digest(r_file, new[4], new[2]):
                problems.append(f"untouchedChanged:{_part_kind('/' + name)}")
    return problems, compared


def load_json(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return {}


def optimize_04(binary, source, work, name, timeout, confirm, extra=()):
    """One `xlopt optimize`: how the process ended, its report, the copy and the list of what was removed."""
    target = os.path.join(work, name + os.path.splitext(source)[1])
    report, listing = os.path.join(work, name + ".json"), os.path.join(work, name + ".txt")
    run = spawn([binary, "optimize", source, "--out", target, "--confirm", ",".join(confirm), "--format", "json",
                 "--report", report, "--lang", "en", *extra], os.path.join(work, "stdout"), timeout)
    return run, load_json(report), target, listing


def still_removed(report):
    """What a second run would take out, by a dry run of the copy. A group of names stays on offer when all of it is
    held by names that are not ticked, so for names and links the plan counts, not the offer."""
    book = report.get("book") or {}
    selected = {o["id"]: o for o in report.get("opportunities") or [] if o["selected"] and o["id"] != "PKG-001"}
    found = {i for i, o in selected.items()
             if not i.startswith(("NAME-", "LINK-")) and o.get("verdict") != "nothingToGain"}
    if any(group["removed"] for group in book.get("names") or []):
        found.add("NAME-001")
    if book.get("links"):
        found.add("LINK-001")
    return sorted(found)


def check04_book(entry, source, args, scratch, reference):
    """One book through the release build: the copy with everything of `--selection`, its list, `validate`, the
    reference part by part, the estimate, a second run over the copy; with `--baseline` the time and the memory of an
    older build on the same book. A row of codes and numbers."""
    confirm, groups = SELECTIONS_04[args.selection]
    row = {"corpus": entry["corpus"], "file": entry["file"], "gate": entry["gate"], "size": os.path.getsize(source),
           "problems": []}
    problems = row["problems"]
    work = tempfile.mkdtemp(dir=scratch)
    try:
        run, report, target, listing = optimize_04(args.binary, source, work, "all", args.timeout, confirm,
                                                   ("--removed-list", os.path.join(work, "all.txt")))
        row.update({key: run[key] for key in ("exit", "signal", "seconds", "rss", "timeout")})
        if run["timeout"] or run["signal"] or run["exit"] not in OPTIMIZE_ANSWERS:
            problems.append(f"exit-{run['exit'] if run['exit'] is not None else 'signal'}")
        row["outcome"] = report.get("outcome")
        offers = report.get("opportunities") or []
        row["offered"], row["selected"] = [o["id"] for o in offers], report.get("selected") or []
        if args.baseline:
            old = optimize_04(args.baseline, source, work, "old", args.timeout, CONFIRMATIONS_04[:7])[0]
            row["baseline"] = {key: old[key] for key in ("exit", "seconds", "rss")}
        if row["outcome"] != "written":
            if os.path.exists(target):
                problems.append("fileWithoutWritten")
            return row
        row["resultSize"], row["resultSha"] = os.path.getsize(target), sha256_of(target)
        if (report.get("l1") or {}).get("passed") is not True:
            problems.append("l1")
        # L2 has nothing to look at when only whole parts went or were recompressed
        by_rule = any(o.startswith(("RANGE-", "NAME-", "LINK-")) for o in row["selected"])
        if (report.get("l2") or {}).get("passed") is not True and (report.get("l2") or by_rule):
            problems.append("l2")
        if row["resultSize"] != report["sizes"]["after"]:
            problems.append("sizeNotAsReported")
        row["guess"] = {o["id"]: o["heuristic"]["bytes"] for o in offers if o["selected"] and o.get("heuristic")}
        row["measured"] = {o["id"]: o.get("actual") or 0 for o in offers if o["selected"]}
        row["guessTotal"], row["measuredTotal"] = sum(row["guess"].values()), row["size"] - row["resultSize"]

        mine = read_removed_list(listing)
        row["namesRemoved"], row["linksRemoved"] = len(mine["names"]), len(mine["links"])
        listing_again = os.path.join(work, "validate.txt")
        check = spawn([args.binary, "validate", source, target, "--format", "json", "--removed-list", listing_again,
                       "--lang", "en"], os.path.join(work, "validate.json"), args.timeout)
        row["validate"] = {key: check[key] for key in ("exit", "seconds", "rss")}
        if check["exit"] == 2 and entry["file"].lower().endswith(".xlsb"):
            row["validate"]["refused"] = True                    # it compares XML books only
        elif check["exit"] != 0:
            problems.append(f"validate-{check['exit']}")
        elif not os.path.isfile(listing_again) or read_removed_list(listing_again) != mine:
            problems.append("listsDiffer")

        wanted = reference.result()
        if "error" in wanted:
            problems.append(f"reference-{wanted['error']}")
        else:
            row["referenceSeconds"] = wanted["seconds"]
            row["against"] = {}
            for kind in ("names", "links"):
                ours, theirs = set(mine[kind]), set(wanted[kind])
                row["against"][kind] = [len(ours - theirs), len(theirs - ours)]
                if ours - theirs:
                    problems.append(f"{kind}RemovedMore")       # than the reference: it may be in use
                if theirs - ours:
                    problems.append(f"{kind}RemovedLess")
            if any(sum(both) for both in row["against"].values()):   # what is left must still be right
                wanted = reference_copy(source, groups, mine)
            sheets = any(o.startswith("RANGE-") for o in row["selected"])
            kinds = {part["part"].lstrip("/"): part["kind"] for part in report["parts"]}
            skipped = {name for name in kinds if _is_sheet(name) and kinds[name] == "edited"} if sheets else set()
            found, row["partsCompared"] = compare_with_reference(source, target, wanted["parts"], kinds, skipped)
            problems += found
            if skipped:                                          # the sheets, without the rules that cut them
                run, report, plain, _ = optimize_04(args.binary, source, work, "plain", args.timeout, confirm,
                                                    ("--only", "NAME-001,LINK-001,PKG-003,META-001"))
                if report.get("outcome") == "written":
                    kinds = {part["part"].lstrip("/"): part["kind"] for part in report["parts"]}
                    found, compared = compare_with_reference(source, plain, wanted["parts"], kinds, set())
                    row["partsCompared"] = compared
                    problems += [f"plain-{code}" for code in found]
                elif report.get("outcome") != "nothingToOptimize" or mine["names"] or mine["links"]:
                    problems.append("plainNotWritten")

        again = spawn([args.binary, "optimize", target, "--dry-run", "--confirm", ",".join(confirm), "--format", "json"],
                      os.path.join(work, "again.json"), args.timeout)
        second = load_json(os.path.join(work, "again.json"))
        row["again"] = still_removed(second)
        if again["exit"] != 0:
            problems.append("againFailed")
        # a number in a text holds another link once the numbers move (LINK-001): the only one a second run may offer
        problems += [f"again-{o}" for o in row["again"] if o != "LINK-001"]
        return row
    finally:
        shutil.rmtree(work, ignore_errors=True)


def offers_04(entry, source, args, scratch):
    """What is offered for a book, for the choice of the set: a dry run, nothing is written."""
    out = os.path.join(scratch, "offers.json")
    run = spawn([args.binary, "optimize", source, "--dry-run", "--confirm", ",".join(CONFIRMATIONS_04), "--format",
                 "json", "--lang", "en"], out, args.timeout)
    report = load_json(out)
    row = {"corpus": entry["corpus"], "file": entry["file"], "gate": entry["gate"], "size": os.path.getsize(source),
           "exit": run["exit"], "seconds": run["seconds"], "rss": run["rss"], "outcome": report.get("outcome"),
           "offered": [o["id"] for o in report.get("opportunities") or []],
           "selected": report.get("selected") or [], "problems": [], "content": content_04(source)}
    if run["exit"] not in OPTIMIZE_ANSWERS:
        row["problems"].append(f"exit-{run['exit']}")
    return row


def content_04(path):
    """Macros and queries of a book, by its parts: the file name of the project, the root `DataMashup`."""
    import zipfile
    found = []
    try:
        with zipfile.ZipFile(path) as archive:
            names = [info for info in archive.infolist() if info.file_size <= 64 << 20]
            if any(info.filename.lower().endswith("vbaproject.bin") for info in names):
                found.append("vba")
            for info in names:
                if re.match(r"customxml/.*\.xml$", info.filename, re.I):
                    with archive.open(info) as part:
                        if b"DataMashup" in part.read(4096).replace(b"\0", b""):
                            found.append("powerQuery")
                            break
    except (OSError, ValueError, RuntimeError, NotImplementedError, zipfile.BadZipFile):
        pass                                                     # encrypted, damaged or not a ZIP: rejected anyway
    return found


def check04_summary(rows, args):
    summary = _summary_by_corpus(rows, args.gate, "outcome")
    for corpus in [corpus for corpus in CORPORA if corpus in summary]:
        mine, part = [row for row in rows if row["corpus"] == corpus], summary[corpus]
        part["namesRemoved"] = sum(row.get("namesRemoved", 0) for row in mine)
        part["linksRemoved"] = sum(row.get("linksRemoved", 0) for row in mine)
        part["booksWithNames"] = sum(1 for row in mine if row.get("namesRemoved"))
        part["booksWithLinks"] = sum(1 for row in mine if row.get("linksRemoved"))
        part["partsCompared"] = sum(row.get("partsCompared", 0) for row in mine)
        part["secondRunOffersLinks"] = sum(1 for row in mine if row.get("again") == ["LINK-001"])
        part["maxSeconds"] = max(row["seconds"] for row in mine)
        part["maxRss"] = max(row["rss"] for row in mine)
        old = [row for row in mine if (row.get("baseline") or {}).get("exit") in (0, 4) and row["exit"] in (0, 4)]
        if old:
            more = [row["rss"] - row["baseline"]["rss"] for row in old]
            part["baseline"] = {
                "books": len(old), "seconds": round(sum(row["baseline"]["seconds"] for row in old), 1),
                "secondsNow": round(sum(row["seconds"] for row in old), 1), "rssMoreMax": max(more),
                "rssOver": [book_name(corpus, row["file"]) for row, extra in zip(old, more) if extra > RSS_OVER_03]}
    summary["accuracy"] = accuracy_totals(rows)
    return summary


def check04_command(args):
    """`xlopt` as a process on every selected book, one at a time so that time and memory mean something; the reference
    works before that, `--jobs` books at once. Aggregates only; `--rows` keeps codes and numbers per book."""
    from concurrent.futures import ProcessPoolExecutor
    manifests = {corpus: load_manifest(args.corpus_dir, corpus) for corpus in CORPORA}
    entries = select(args, manifests)
    if not entries:
        sys.exit("check04: no books selected")
    args.binary = _binary(args)
    for path in (args.binary, args.baseline):
        if path and not os.access(path, os.X_OK):
            sys.exit(f"check04: {path} is not executable")
    wanted = {}
    if args.gate:
        with open(os.path.join(args.corpus_dir, "gates.json"), encoding="utf-8") as handle:
            wanted = {(e["corpus"], e["file"]): e.get("outcome") for e in json.load(handle)[args.gate]}
    scratch = tempfile.mkdtemp(prefix="xlopt-check04-")
    started = time.perf_counter()
    try:
        sources = [os.path.join(args.corpus_dir, entry["corpus"], entry["file"]) for entry in entries]
        for entry, source in zip(entries, sources):
            if entry["sha256"] and sha256_of(source) != entry["sha256"]:
                sys.exit(f"check04: {entry['corpus']}/{book_name(entry['corpus'], entry['file'])}: SHA-256 differs")
        print(f"check04: {len(entries)} books, selection {args.selection}", flush=True)
        rows = []
        if args.offers:
            rows = [offers_04(entry, source, args, scratch) for entry, source in zip(entries, sources)]
        else:
            with ProcessPoolExecutor(max_workers=args.jobs) as pool:
                # big books first: they are the ones to wait for
                order = sorted(range(len(sources)), key=lambda i: -os.path.getsize(sources[i]))
                later = {i: pool.submit(reference_copy, sources[i], SELECTIONS_04[args.selection][1]) for i in order}
                for done, i in enumerate(order, 1):
                    later[i].exception()                         # wait: nothing else may run while xlopt is measured
                    if done % 25 == 0:
                        print(f"  reference {done}/{len(order)}", flush=True)
            for index, (entry, source) in enumerate(zip(entries, sources)):
                row = check04_book(entry, source, args, scratch, later[index])
                expected = wanted.get((entry["corpus"], entry["file"]))
                if expected and OUTCOMES_04.get(row["outcome"]) != expected:
                    row["problems"].append(f"outcome-{row['outcome']}-not-{expected}")
                rows.append(row)
                if row["problems"]:
                    print(f"  FAIL {entry['corpus']}/{book_name(entry['corpus'], entry['file'])}: "
                          f"{', '.join(sorted(set(row['problems'])))}", flush=True)
                elif (index + 1) % 25 == 0:
                    print(f"  {index + 1}/{len(entries)}", flush=True)
        summary = check04_summary(rows, args)
        summary["selection"] = args.selection
        error = summary["accuracy"]["error"]
        over = args.gate and not args.offers and not args.files and (error is None or abs(error) > ACCURACY_LIMIT)
        # the set has books that must not be written: their outcomes are checked above, not by `_finish`
        args.gate = None
        code = _finish("check04", args, rows, entries, summary, started)
        if over:
            print(f"check04: the estimate is off by {error}, the limit is {ACCURACY_LIMIT}")
        return 1 if over else code
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def gate04_command(args):
    """The set `gate-0.4` (Q-05, 200 books) from the rows of `check04 --offers` over both corpora: every book of
    `gate-0.3`; every book with an operation of NAME-001 or LINK-001; every book with macros or Power Query, whatever
    it comes to; then, as `gate-0.3` was filled, public books with META-001 or PKG-003 (more of them, larger, by name)
    and the largest written ones. A book where `xlopt` failed is not taken but named."""
    with open(args.from_rows, encoding="utf-8") as handle:
        rows = {(row["corpus"], row["file"]): row for row in (json.loads(line) for line in handle if line.strip())}
    manifests = {corpus: load_manifest(args.corpus_dir, corpus) for corpus in CORPORA}
    path = os.path.join(args.corpus_dir, "gates.json")
    with open(path, encoding="utf-8") as handle:
        gates = json.load(handle)
    missing = [corpus for corpus in CORPORA if set(manifests[corpus]) - {file for c, file in rows if c == corpus}]
    if missing:
        sys.exit(f"gate04: no rows for some books of {', '.join(missing)}")
    for key in [key for key, row in rows.items() if row["problems"] or row["outcome"] not in OUTCOMES_04]:
        print(f"failed, not taken: {key[0]}/{book_name(*key)}")
        del rows[key]

    def covers(row):
        return sorted(set(row["offered"]) | set(row["content"]))

    def extra(row):
        return sum(1 for o in row["offered"] if o == "PKG-003" or o.startswith("META-001"))
    ordered = sorted(rows.values(), key=lambda r: (r["corpus"], r["file"]))
    written = sorted((r for r in ordered if r["corpus"] == "public" and OUTCOMES_04[r["outcome"]] == "written"),
                     key=lambda r: (-r["size"], r["file"]))
    old = {(entry["corpus"], entry["file"]) for entry in gates["gate-0.3"]}
    stages = [
        ("gate-0.3", [r for r in ordered if (r["corpus"], r["file"]) in old]),
        ("names and links", [r for r in ordered if any(o.startswith(("NAME-", "LINK-")) for o in r["offered"])]),
        ("macros and queries", [r for r in ordered if r["content"]]),
        ("META-001, PKG-003", sorted((r for r in written if extra(r)), key=lambda r: -extra(r))),
        ("largest", written)]
    chosen, required = {}, 3
    for number, (stage, some) in enumerate(stages):
        before = len(chosen)
        for row in some:
            if number < required or len(chosen) < GATE_04_SIZE:
                chosen.setdefault((row["corpus"], row["file"]), row)
        print(f"{stage}: {len(chosen) - before} added of {len(some)}")
    if len(chosen) != GATE_04_SIZE or old - set(chosen):
        sys.exit(f"gate04: {len(chosen)} books, {len(old - set(chosen))} of gate-0.3 are missing")
    entries = []
    for key in sorted(chosen):
        digest = sha256_of(os.path.join(args.corpus_dir, *key))
        if digest != manifests[key[0]][key[1]]["sha256"]:
            sys.exit(f"gate04: {key[0]}/{book_name(*key)}: SHA-256 differs from the manifest")
        entries.append({"corpus": key[0], "file": key[1], "sha256": digest, "covers": covers(chosen[key]),
                        "outcome": OUTCOMES_04[chosen[key]["outcome"]]})
    gates[GATE_04] = entries
    atomic_write(path, json.dumps(gates, ensure_ascii=False, indent=1, sort_keys=True) + "\n")
    for title, value in (("covers", lambda e: e["covers"]), ("outcome", lambda e: [e["outcome"]])):
        print(f"{title:<32} private  public")
        for one in sorted({x for entry in entries for x in value(entry)}):
            count = [sum(1 for e in entries if e["corpus"] == corpus and one in value(e)) for corpus in CORPORA]
            print(f"{one:<32} {count[0]:>7}  {count[1]:>6}")
    return 0


def build_parser():
    parser = argparse.ArgumentParser(prog="corpus.py", description=__doc__.split("\n\n")[0])
    parser.add_argument("--corpus-dir", default=CORPUS, help="folder with private/ public/ gates.json (default: corpus/)")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("gate", help=f"build the gate set {GATE} (25 + 25) in gates.json").set_defaults(handler=gate_command)

    run = commands.add_parser("run", help="analyze every book with the real xlopt process and write corpus/runs/<run>/")
    run.set_defaults(handler=run_command)
    run.add_argument("--gate", help=f"gate set to check and report separately, for example {GATE}")
    run.add_argument("--only-gate", action="store_true", help="run only the books of --gate")
    run.add_argument("--corpora", default="private,public", help="comma separated: private, public")
    run.add_argument("--files", nargs="+", help="only books whose path contains one of these parts")
    run.add_argument("--xlopt", help="the binary to run (default: swift build -c release, then .build/release/xlopt)")
    run.add_argument("--no-build", action="store_true", help="use the existing release build")
    run.add_argument("--skip-swift", action="store_true", help="do not run the Swift corpus suites")
    run.add_argument("--skip-reference", action="store_true", help="do not compare exit codes with the F-01 reference")
    run.add_argument("--timeout", type=int, default=TIMEOUT, help="seconds per process")
    run.add_argument("--name", help="run folder name (default: <date>_<commit>)")

    bench = commands.add_parser("bench", help="median time and peak RSS of xlopt analyze on big books -> runs/baseline.json")
    bench.set_defaults(handler=bench_command)
    bench.add_argument("files", nargs="+", help="the books, for example corpus/synthetic/large-100mb.xlsx")
    bench.add_argument("--repeat", type=int, default=3, help="runs per book (default 3)")
    bench.add_argument("--xlopt", help="the binary (default: .build/release/xlopt)")
    bench.add_argument("--timeout", type=int, default=600, help="seconds per run")
    bench.add_argument("--label", help="a note kept in the baseline, for example the commit")

    diff = commands.add_parser("diff", help="compare a run with the accepted snapshot, by meaning")
    diff.set_defaults(handler=diff_command)
    diff.add_argument("run", help="run folder name under corpus/runs/ or a path")
    diff.add_argument("snapshot", nargs="?", help=f"snapshot folder (default: corpus/{SNAPSHOT})")

    accept = commands.add_parser("accept", help=f"make a run the accepted snapshot corpus/{SNAPSHOT}")
    accept.set_defaults(handler=accept_command)
    accept.add_argument("run", help="run folder name under corpus/runs/ or a path")
    accept.add_argument("--force", action="store_true", help="accept a run that has failures")

    weight = commands.add_parser("weightcheck", help="check the A-01 weight map against the ZIP records and zipinfo -l "
                                 "(default: 10 books of section 5)")
    weight.set_defaults(handler=weightcheck_command)
    weight.add_argument("files", nargs="*", help="other books to check instead of the ten (paths)")
    weight.add_argument("--gate", help=f"check every ZIP book of a gate set instead, for example {GATE}")
    weight.add_argument("--xlopt", help="the binary (default: .build/release/xlopt)")

    optimize = commands.add_parser("optimize", help="every operation of a catalog on every book, results in a temporary "
                                   "folder: L1, refusals, saving (design 2.2, T13)")
    optimize.set_defaults(handler=optimize_command)
    optimize.add_argument("--gate", help="only the books of this set of gates.json, for example gate-0.3")
    optimize.add_argument("--corpora", default="private,public", help="comma separated: private, public")
    optimize.add_argument("--files", nargs="+", help="only books whose path contains one of these parts")
    optimize.add_argument("--release", action="store_true", help="build the tests with -c release (much faster)")
    optimize.add_argument("--summary", help="also write the aggregates as JSON to this path (outside the repository)")
    optimize.add_argument("--catalog", choices=("0.2", "0.3"), default="0.2", help="the operations of a release")
    optimize.add_argument("--selection", choices=("all", "default"), default="all",
                          help="0.3 only: everything offered with every confirmation, or what needs none")
    optimize.add_argument("--rows", help="keep the rows (codes and numbers per book) as JSON Lines, outside the repository")

    accuracy = commands.add_parser("accuracy", help="the heuristic estimate against the dry run, book by book (Q-04)")
    accuracy.set_defaults(handler=accuracy_command)
    accuracy.add_argument("--gate", help="only the books of this set of gates.json, for example gate-0.3")
    accuracy.add_argument("--corpora", default="private,public", help="comma separated: private, public")
    accuracy.add_argument("--files", nargs="+", help="only books whose path contains one of these parts")
    accuracy.add_argument("--release", action="store_true", help="build the tests with -c release (much faster)")
    accuracy.add_argument("--rows", help="keep the rows (ids and numbers per book) as JSON Lines, outside the repository")

    anonymize = commands.add_parser("anonymize", help="xlopt anonymize on every book, the copy checked independently "
                                    "and deleted: refusals, L1, audit, growth, A-3 (design 2.6, T10)")
    anonymize.set_defaults(handler=anonymize_command, gate=None, only_gate=False)
    anonymize.add_argument("--corpora", default="private,public", help="comma separated: private, public")
    anonymize.add_argument("--files", nargs="+", help="only books whose path contains one of these parts")
    anonymize.add_argument("--extra", nargs="+", help="other books (paths), timed and checked, e.g. corpus/synthetic/*")
    anonymize.add_argument("--scrub-opaque", action="store_true", help="pass --scrub-opaque (АН-2): fill opaque content")
    anonymize.add_argument("--xlopt", help="the binary (default: swift build -c release, then .build/release/xlopt)")
    anonymize.add_argument("--no-build", action="store_true", help="use the existing release build")
    anonymize.add_argument("--timeout", type=int, default=ANONYMIZE_TIMEOUT, help="seconds per process")
    anonymize.add_argument("--summary", help="also write the aggregates as JSON to this path (outside the repository)")
    anonymize.add_argument("--rows", help="keep the rows (codes and numbers per book) as JSON Lines, outside the repository")
    anonymize.add_argument("--from-rows", help="summarize the rows of an earlier run instead of running xlopt")
    roundtrip = commands.add_parser("roundtrip", help="xlopt optimize (every LOW and MEDIUM) on every book, the copy "
                                    "compared with the source part by part and by analyze (task 2.9, V-01/V-02)")
    roundtrip.set_defaults(handler=roundtrip_command)
    noop = commands.add_parser("noop", help="Execution with an empty plan on every book: the copy equals the source "
                               "part by part, raw (V-01)")
    noop.set_defaults(handler=noop_command)
    noop.add_argument("--release", action="store_true", help="build the tests with -c release (much faster)")
    for mode in (roundtrip, noop):
        mode.add_argument("--gate", help=f"gate set whose books must all be written, for example {GATE_02}")
        mode.add_argument("--only-gate", action="store_true", help="run only the books of --gate")
        mode.add_argument("--corpora", default="private,public", help="comma separated: private, public")
        mode.add_argument("--files", nargs="+", help="only books whose path contains one of these parts")
        mode.add_argument("--summary", help="also write the aggregates as JSON to this path (outside the repository)")
        mode.add_argument("--rows", help="keep the rows (codes and numbers per book) as JSON Lines, outside the repository")
        mode.add_argument("--compare", help="rows of an earlier run on the same books: results must match to the byte")
    roundtrip.add_argument("--xlopt", help="the binary (default: swift build -c release, then .build/release/xlopt)")
    roundtrip.add_argument("--no-build", action="store_true", help="use the existing release build")
    roundtrip.add_argument("--timeout", type=int, default=ANONYMIZE_TIMEOUT, help="seconds per process")

    gate02 = commands.add_parser("gate02", help=f"build the set {GATE_02} (100 writable books) from roundtrip rows")
    gate02.set_defaults(handler=gate02_command)
    gate02.add_argument("from_rows", help="rows of a roundtrip run over both corpora (--rows)")

    check04 = commands.add_parser("check04", help="release 0.4 on every book: list of what was removed, L1, L2, "
                                  "validate, the reference part by part, the estimate, time and memory (4.2, T22)")
    check04.set_defaults(handler=check04_command)
    check04.add_argument("--gate", help=f"a set of gates.json whose outcomes are checked, for example {GATE_04}")
    check04.add_argument("--only-gate", action="store_true", help="run only the books of --gate")
    check04.add_argument("--corpora", default="private,public", help="comma separated: private, public")
    check04.add_argument("--files", nargs="+", help="only books whose path contains one of these parts")
    check04.add_argument("--selection", choices=tuple(SELECTIONS_04), default="all",
                         help="every operation, or without the groups of names that are not ticked at first")
    check04.add_argument("--offers", action="store_true", help="only a dry run: the rows gate04 chooses from")
    check04.add_argument("--baseline", help="an older xlopt, to compare time and memory with (0.3)")
    check04.add_argument("--jobs", type=int, default=3, help="books the reference reads at once (default 3)")
    check04.add_argument("--xlopt", help="the binary (default: swift build -c release, then .build/release/xlopt)")
    check04.add_argument("--no-build", action="store_true", help="use the existing release build")
    check04.add_argument("--timeout", type=int, default=ANONYMIZE_TIMEOUT, help="seconds per process")
    check04.add_argument("--summary", help="also write the aggregates as JSON to this path (outside the repository)")
    check04.add_argument("--rows", help="keep the rows (codes and numbers per book) as JSON Lines, outside the repository")
    check04.add_argument("--compare", help="rows of an earlier run on the same books: results must match to the byte")

    gate04 = commands.add_parser("gate04", help=f"build the set {GATE_04} ({GATE_04_SIZE} books) from check04 --offers")
    gate04.set_defaults(handler=gate04_command)
    gate04.add_argument("from_rows", help="rows of `check04 --offers` over both corpora (--rows)")
    return parser


def main(argv):
    args = build_parser().parse_args(argv)
    return args.handler(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
