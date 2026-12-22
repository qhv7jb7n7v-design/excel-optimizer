#!/usr/bin/env python3
"""Independent checker for techcard F-07 (xlopt anonymize). Dev tool only, stdlib only.

Two modes:
  check_f07.py <Tests/Fixtures/F-07>
      Self-check of the SOURCE fixtures against expected.json: the archive is sound, every marker really sits in the
      part (and in the form) that expected.json says, 'keep' strings are present, XML parts are well-formed (except
      the deliberately broken ones), the negative fixtures really have the property they are named for.
  check_f07.py <Tests/Fixtures/F-07> --results <dir>
      Check anonymized results (<dir>/<fixture name>, produced by `xlopt anonymize`; for refusal fixtures run with
      --scrub-opaque/--confirm as described in expected.json and name the output <fixture name>.scrubbed):
        * no marker in ANY byte of ANY part: raw bytes as UTF-8 and as UTF-16LE, and the text after decoding XML
          entities, CDATA, _xHHHH_ and %HH (so escaped spellings cannot hide a leak);
        * same entries in the same order, same uncompressed size of every part, CRC valid;
        * XML parts: identical once text nodes and attribute values are masked (only values may differ);
        * images: same signature and size in pixels;  'keep' strings still present;
        * 'fillerParts' (filled under --scrub-opaque) are not checked as XML: only size and leaks;
        * refusal fixtures (writesFile=false): no result file exists for them.
Exit code 1 on any failure. Python is run with -I (nothing is imported from the current directory).
"""
import json
import os
import re
import struct
import sys
import urllib.parse
import zipfile
import zlib
from xml.parsers import expat


def load_zip(path):
    z = zipfile.ZipFile(path)
    bad = z.testzip()
    if bad:
        raise ValueError(f"CRC mismatch in {bad}")
    return z, [(i.filename, z.read(i)) for i in z.infolist()]


def well_formed(data):
    p = expat.ParserCreate()
    try:
        p.Parse(data, True)
        return True
    except expat.ExpatError:
        return False


def is_xml_name(n):
    return n.endswith((".xml", ".rels", ".vml"))


def decode_text(data):
    """Best-effort text of a part with XML escapes resolved (for leak search in disguised spellings)."""
    if data[:2] in (b"\xff\xfe", b"\xfe\xff"):
        t = data.decode("utf-16", errors="replace")
    else:
        t = data.decode("utf-8", errors="replace")
    t = re.sub(r"<!\[CDATA\[(.*?)\]\]>", r"\1", t, flags=re.S)
    t = re.sub(r"&#x([0-9A-Fa-f]+);", lambda m: chr(int(m.group(1), 16)) if int(m.group(1), 16) < 0x110000 else "", t)
    t = re.sub(r"&#([0-9]+);", lambda m: chr(int(m.group(1))) if int(m.group(1)) < 0x110000 else "", t)
    t = re.sub(r"_x([0-9A-Fa-f]{4})_", lambda m: chr(int(m.group(1), 16)), t)
    t = t.replace("&amp;", "&").replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", '"').replace("&apos;", "'")
    return t + "\n" + urllib.parse.unquote(t)


def leaks(entries, markers):
    """[(part, marker, how)] for every marker found in any byte of any part."""
    found = []
    uniq = sorted({m["marker"] for m in markers})
    for name, data in entries:
        txt = decode_text(data)
        for mk in uniq:
            if mk.encode("utf-8") in data:
                found.append((name, mk, "utf-8"))
            elif mk.encode("utf-16-le") in data:
                found.append((name, mk, "utf-16le"))
            elif mk.encode("utf-16-be") in data:
                found.append((name, mk, "utf-16be"))
            elif mk in txt:
                found.append((name, mk, "decoded"))
    return found


def mask_xml(data):
    t = data.decode("utf-16" if data[:2] in (b"\xff\xfe", b"\xfe\xff") else "utf-8", errors="replace")
    t = re.sub(r"<!\[CDATA\[.*?\]\]>", "<![CDATA[]]>", t, flags=re.S)
    t = re.sub(r"<!--.*?-->", "<!---->", t, flags=re.S)
    t = re.sub(r'(=\s*)"[^"]*"', r'\1""', t)
    t = re.sub(r"(=\s*)'[^']*'", r"\1''", t)
    t = re.sub(r">[^<]*<", "><", t)
    return t


def image_info(name, data):
    """(format, width, height) or None."""
    if data[:8] == b"\x89PNG\r\n\x1a\n" and data[12:16] == b"IHDR":
        w, h = struct.unpack(">II", data[16:24])
        return ("png", w, h)
    if data[:3] == b"GIF":
        w, h = struct.unpack("<HH", data[6:10])
        return ("gif", w, h)
    if data[:2] == b"\xff\xd8":
        i = 2
        while i + 4 <= len(data):
            if data[i] != 0xFF:
                break
            m = data[i + 1]
            n = struct.unpack(">H", data[i + 2:i + 4])[0]
            if m in (0xC0, 0xC1, 0xC2):
                h, w = struct.unpack(">HH", data[i + 5:i + 9])
                return ("jpeg", w, h)
            i += 2 + n
    return None


# ------------------------------------------------------------------ self-check of the sources

def check_source(folder, name, e):
    errs = []
    path = os.path.join(folder, name)
    try:
        z, ents = load_zip(path)
    except Exception as ex:  # noqa: BLE001
        return [f"unreadable archive: {ex}"]
    parts = dict(ents)
    for mk in e.get("markers", []):
        data = parts.get(mk["part"])
        if data is None:
            errs.append(f"{mk['marker']!r}: part {mk['part']} not in archive")
            continue
        written = mk.get("as", mk["marker"])
        enc = {"utf-16le": "utf-16-le", "utf-16be": "utf-16-be"}.get(mk.get("encoding"), "utf-8")
        if written.encode(enc) not in data:
            errs.append(f"marker {mk['marker']!r} ({mk['kind']}) not found in {mk['part']} as written {written!r} ({enc})")
    for k in e.get("keep", []):
        data = parts.get(k["part"])
        if data is None or k["text"].encode("utf-8") not in data:
            errs.append(f"keep {k['text']!r} missing in {k['part']}")
    for n, d in ents:
        if is_xml_name(n) and not well_formed(d):
            deliberate = (e.get("kind") == "neg" and ("vml" in n or e["expect"].get("refusal") == "unsupportedEncoding"))
            if not deliberate:
                errs.append(f"{n}: not well-formed XML")
        if e.get("kind") == "pos" and n.endswith(".vml") is False and False:
            pass
    for p, (w, h) in (e.get("images") or {}).items():
        info = image_info(p, parts.get(p, b""))
        if not info or (info[1], info[2]) != (w, h):
            errs.append(f"{p}: size {info} != {(w, h)}")
    if e.get("kind") == "neg":
        ex = e["expect"]["refusal"]
        names = [n for n, _ in ents]
        if ex == "unsupportedFormat" and "xl/workbook.bin" not in names:
            errs.append("neg_xlsb: no xl/workbook.bin")
        if ex == "unsupportedEncoding":
            sheet = parts.get("xl/worksheets/sheet1.xml", b"")
            if sheet[:2] != b"\xff\xfe" or well_formed(sheet) and False:
                errs.append("neg_utf16: sheet1.xml is not UTF-16LE with BOM")
        if ex == "opaqueContent":
            vml = [d for n, d in ents if n.endswith(".vml")]
            vba = [d for n, d in ents if n.endswith("vbaProject.bin")]
            rich = [d for n, d in ents if n.startswith("xl/richData/")]
            instruction = any(n.endswith(".xml") and b"<?zq " in d for n, d in ents)
            if not vml and not vba and not rich and not instruction:
                errs.append("neg opaque: neither VML, vbaProject.bin nor richData")
            if vml and well_formed(vml[0]):
                errs.append("neg_vml_unparseable: VML is well-formed (must not be)")
        if ex == "signedPackage" and "_xmlsignatures/sig1.xml" not in names:
            errs.append("neg_signed: no signature part")
        if ex == "archiveMetadata" and not zipfile.ZipFile(path).comment:
            errs.append("neg_zip_comment: the archive has no comment")
        if ex == "outputIsSource":
            pass
    return errs


# ------------------------------------------------------------------ result check

def filler_parts(e):
    """Parts that --scrub-opaque replaces by a same-length filler ('fillerParts' of any with* expectation)."""
    out = []
    for v in e.get("expect", {}).values():
        if isinstance(v, dict):
            out += v.get("fillerParts", [])
    return out


def check_result(folder, name, e, rdir, scrubbed=False):
    errs = []
    res = os.path.join(rdir, name + (".scrubbed" if scrubbed else ""))
    src = os.path.join(folder, name)
    writes = e.get("expect", {}).get("writesFile", True) if e["kind"] == "neg" else True
    if e["kind"] == "neg" and not scrubbed:
        if os.path.exists(res):
            errs.append("refusal fixture left a result file")
        if e["expect"].get("sourceUnchanged"):
            pass
        return errs
    if not os.path.exists(res):
        return ["no result file"]
    try:
        _, rents = load_zip(res)
        _, sents = load_zip(src)
    except Exception as ex:  # noqa: BLE001
        return [f"unreadable result: {ex}"]
    sn, rn = [n for n, _ in sents], [n for n, _ in rents]
    if sn != rn:
        errs.append(f"entries differ: {sorted(set(sn) ^ set(rn))[:5] or 'order'}")
        return errs
    rparts, sparts = dict(rents), dict(sents)
    fillers = set(filler_parts(e)) if scrubbed else set()
    for n in sn:
        if len(rparts[n]) != len(sparts[n]):
            errs.append(f"{n}: uncompressed size {len(rparts[n])} != {len(sparts[n])}")
        if n in fillers:
            continue  # replaced by a same-length filler (--scrub-opaque): not XML any more, size and leaks only
        if is_xml_name(n) and well_formed(sparts[n]):
            if not well_formed(rparts[n]):
                errs.append(f"{n}: result is not well-formed XML")
            elif mask_xml(rparts[n]) != mask_xml(sparts[n]):
                errs.append(f"{n}: markup differs (not only text/attribute values)")
        if n.startswith("xl/media/"):
            a, b = image_info(n, sparts[n]), image_info(n, rparts[n])
            if a != b:
                errs.append(f"{n}: image {a} -> {b}")
    for lk in leaks(rents, e.get("markers", [])):
        errs.append(f"LEAK {lk[1]!r} in {lk[0]} ({lk[2]})")
    for k in e.get("keep", []):
        if k["text"].encode("utf-8") not in rparts.get(k["part"], b""):
            errs.append(f"keep lost: {k['text']!r} in {k['part']}")
    return errs


def main():
    args = [a for a in sys.argv[1:]]
    results = None
    if "--results" in args:
        i = args.index("--results")
        results = args[i + 1]
        del args[i:i + 2]
    folder = args[0] if args else "Tests/Fixtures/F-07"
    exp = json.load(open(os.path.join(folder, "expected.json"), encoding="utf-8"))["fixtures"]
    fails = ok = 0
    for name, e in sorted(exp.items()):
        errs = check_source(folder, name, e)
        label = "source"
        if results:
            label = "result"
            errs = check_result(folder, name, e, results)
            if e["kind"] == "neg" and os.path.exists(os.path.join(results, name + ".scrubbed")):
                errs += ["(scrubbed) " + x for x in check_result(folder, name, e, results, True)]
        if errs:
            fails += 1
            print(f"FAIL {name} [{label}]")
            for x in errs[:12]:
                print("     ", x)
        else:
            ok += 1
            print(f"ok   {name} [{label}]")
    print(f"{ok}/{ok + fails}")
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
