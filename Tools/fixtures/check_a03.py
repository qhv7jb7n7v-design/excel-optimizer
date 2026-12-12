#!/usr/bin/env python3
"""Check the A-03 prototype against Tests/Fixtures/A-03/expected.json. Dev tool only.

Besides the expected facts, every file is checked for the techcard invariants (SHA-256 of the unpacked part,
media weight) and analyzed with network access disabled.
Usage: python3 check_a03.py <fixtures_dir>   (exit code 1 on any failure)
"""
import hashlib
import json
import os
import socket
import sys
import tracemalloc
import zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from a03_reference_images import analyze  # noqa: E402


def no_network(*_a, **_k):
    raise AssertionError("the analyzer tried to open a network connection")


socket.socket.connect = no_network
socket.getaddrinfo = no_network


def usage_key(u):
    return f"{u['kind']}:{u['sizeSource']}" + (":byRelationship" if u["countedByRelationshipOnly"] else "")


def facts(r):
    """What a Strict copy must share with its Transitional twin."""
    return [(i["part"], i["sha256"], i["pixelSize"], i["effectivePPI"], sorted(map(usage_key, i["usages"])))
            for i in r["images"]], [f["code"] for f in r["findings"]]


def check(d, name, e):
    path = os.path.join(d, name)
    tracemalloc.start()
    r = analyze(path)
    peak = tracemalloc.get_traced_memory()[1]
    tracemalloc.stop()
    errs = []

    def eq(what, got, want):
        if got != want:
            errs.append(f"{what}: {got!r} != {want!r}")

    images = {i["part"]: i for i in r["images"]}
    eq("images", sorted(images), sorted(e["images"]))
    for part, want in e["images"].items():
        got = images.get(part)
        if not got:
            continue
        actual = dict(sha256=got["sha256"], format=got["formatBySignature"], pixels=got["pixelSize"],
                      usages=sorted(map(usage_key, got["usages"])), ppi=got["effectivePPI"], dpi=got["dpi"],
                      owner=got["owner"], role=got["role"], sameBytesAs=got["sameBytesAs"],
                      contentFormat=got["formatByContentType"], vectorFrameMM=got["vectorFrameMM"])
        for k, v in want.items():
            eq(f"{part} {k}", actual[k], v)
    eq("findings", sorted(f["code"] for f in r["findings"]), e["findings"])
    eq("groups", sorted(g["parts"] for g in r["duplicateGroups"]), e["groups"])
    eq("external", sorted(x["targetSha256"] for x in r["externalImages"]), e["external"])
    if "externalKinds" in e:
        eq("external kinds", sorted(k for x in r["externalImages"] for k in x["kinds"]), e["externalKinds"])
    if "svgPair" in e:
        eq("involvesSvgPair", any(g["involvesSvgPair"] for g in r["duplicateGroups"]), e["svgPair"])
    if images:  # a rejected file may not be a ZIP at all
        with zipfile.ZipFile(path) as z:
            for part, got in images.items():
                eq(f"{part} hash of unpacked bytes", got["sha256"], hashlib.sha256(z.read(part[1:])).hexdigest())
    media = sum(i["footprint"] for i in r["images"] if i["role"] != "thumbnail")
    if media > r["mediaCategoryFootprint"]:
        errs.append(f"image footprint {media} > A-01 media {r['mediaCategoryFootprint']}")
    if "maxPeakMB" in e and peak > e["maxPeakMB"] * 1024 * 1024:
        errs.append(f"peak memory {peak >> 20} MB > {e['maxPeakMB']} MB")
    if "sameAs" in e:
        eq(f"same result as {e['sameAs']}", facts(r), facts(analyze(os.path.join(d, e["sameAs"]))))
    return errs


def main(d):
    with open(os.path.join(d, "expected.json")) as f:
        exp = json.load(f)
    fails = 0
    for name, e in sorted(exp.items()):
        try:
            errs = check(d, name, e)
        except Exception as ex:  # a crash is a failure of this fixture, not of the run
            errs = [f"{type(ex).__name__}: {ex}"]
        fails += bool(errs)
        print(("FAIL " if errs else "ok   ") + name + "".join("\n     - " + x for x in errs))
    print(f"\n{len(exp) - fails}/{len(exp)} fixtures pass")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
