#!/usr/bin/env python3
"""String Catalogs → Swift tables (design 1.5 §3): Command Line Tools have no xcstringstool.

    python3 -I Tools/strings.py generate   rewrite Sources/XLReport/Generated/Strings.swift
                                           and Sources/XLApp/Generated/UIKey.swift
    python3 -I Tools/strings.py check      fail if one of them is stale or a catalog is incomplete

All of Localization/*.xcstrings make one set of tables, so a key lives in one catalog only. The keys `ui.*`
(design 1.7 §4) also become the cases of `UIKey`. App/Sources/InfoPlist.xcstrings is compiled by Xcode; here it
is only checked for both languages.

Supported: a plain string with %1$@ / %1$lld / %%, and plural variations of such strings (the runtime picks the
form by the first integer argument). Everything else is refused.
"""

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CATALOGS = ROOT / "Localization"
OUTPUT = ROOT / "Sources/XLReport/Generated/Strings.swift"
UI_OUTPUT = ROOT / "Sources/XLApp/Generated/UIKey.swift"
INFO_PLIST = ROOT / "App/Sources/InfoPlist.xcstrings"
UI_PREFIX = "ui."
UI_KEY = re.compile(r"ui(\.[A-Za-z][A-Za-z0-9]*)(\.[A-Za-z0-9]+)*")
SWIFT_KEYWORDS = frozenset(
    "Any Self Type as associatedtype break case catch class continue default defer deinit do else enum extension "
    "fallthrough false fileprivate for func guard if import in init inout internal is let nil open operator private "
    "protocol public repeat rethrows return self static struct subscript super switch throw throws true try "
    "typealias var where while".split())
PLURAL_FORMS = {"en": ["one", "other"], "ru": ["one", "few", "many", "other"]}
PLACEHOLDER = re.compile(r"%(?:%|(\d+)\$(lld|@))")


class CatalogError(Exception):
    pass


def placeholders(value, where):
    if "%" in PLACEHOLDER.sub("", value):
        raise CatalogError(f"{where}: only %N$@, %N$lld and %% are supported")
    return {(int(number), kind) for number, kind in PLACEHOLDER.findall(value) if number}


def unit(node, where):
    if set(node) != {"stringUnit"}:
        raise CatalogError(f"{where}: unsupported form {sorted(node)}")
    string = node["stringUnit"]
    if string.get("state") != "translated":
        raise CatalogError(f"{where}: state is not 'translated'")
    if not string.get("value"):
        raise CatalogError(f"{where}: empty value")
    return string["value"]


def localization(node, language, where):
    """Returns (entry, placeholders); an entry is a string or a dict of plural forms."""
    if "variations" not in node:
        value = unit(node, where)
        return value, placeholders(value, where)
    if set(node) != {"variations"} or set(node["variations"]) != {"plural"}:
        raise CatalogError(f"{where}: only plural variations are supported")
    forms = node["variations"]["plural"]
    if set(forms) != set(PLURAL_FORMS[language]):
        raise CatalogError(f"{where}: plural forms must be {PLURAL_FORMS[language]}")
    values = {form: unit(child, f"{where}.{form}") for form, child in forms.items()}
    used = set()
    for form, value in values.items():
        used |= placeholders(value, f"{where}.{form}")
    if not any(kind == "lld" for _, kind in used):
        raise CatalogError(f"{where}: a plural needs an integer placeholder")
    return values, used


def unique_names(pairs):
    """json.loads would silently keep the last of two equal keys."""
    result = {}
    for name, value in pairs:
        if name in result:
            raise CatalogError(f"the key '{name}' is written twice")
        result[name] = value
    return result


def read_catalog(path, tables):
    """Adds the strings of one catalog to the tables; a key that is already there is an error."""
    try:
        catalog = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_names)
    except CatalogError as error:
        raise CatalogError(f"{path.name}: {error}") from None
    if catalog.get("sourceLanguage") != "en":
        raise CatalogError(f"{path.name}: sourceLanguage must be 'en'")
    for key, record in catalog["strings"].items():
        where = f"{path.name}: {key}"
        localizations = record.get("localizations", {})
        if set(localizations) != set(PLURAL_FORMS):
            raise CatalogError(f"{where}: needs exactly {sorted(PLURAL_FORMS)}")
        used = {}
        for language, node in localizations.items():
            if key in tables[language]:
                raise CatalogError(f"{where}: the key is in two catalogs")
            tables[language][key], used[language] = localization(node, language, f"{where} [{language}]")
        if used["en"] != used["ru"]:
            raise CatalogError(f"{where}: en and ru use different placeholders")


def load():
    tables = {language: {} for language in PLURAL_FORMS}
    for path in sorted(CATALOGS.glob("*.xcstrings")):
        read_catalog(path, tables)
    # its own namespace: the keys are those of Info.plist
    read_catalog(INFO_PLIST, {language: {} for language in PLURAL_FORMS})
    return tables


def case_name(key):
    """ui.analyze.cancel → analyzeCancel"""
    if not UI_KEY.fullmatch(key):
        raise CatalogError(f"{key}: a UI key is 'ui.' and dot-separated words of latin letters and digits")
    words = key[len(UI_PREFIX):].split(".")
    name = words[0][0].lower() + words[0][1:] + "".join(word[0].upper() + word[1:] for word in words[1:])
    return f"`{name}`" if name in SWIFT_KEYWORDS else name


def render_ui_keys(tables):
    names = {}
    for key in sorted(tables["en"]):
        if not key.startswith(UI_PREFIX):
            continue
        name = case_name(key)
        if name in names:
            raise CatalogError(f"{names[name]} and {key}: both give the case {name} of UIKey")
        names[name] = key
    if not names:
        raise CatalogError("no 'ui.' keys: UIKey would have no cases")
    lines = [
        "// swift-format-ignore-file",
        "// Generated by Tools/strings.py from the `ui.*` keys of Localization/*.xcstrings. Do not edit.",
        "",
        "/// Keys of the interface texts (design 1.7 §4): a misspelled key does not compile.",
        "public enum UIKey: String, CaseIterable, Sendable {",
    ]
    lines += [f"    case {name} = {literal(key)}" for name, key in names.items()]
    lines.append("}")
    return "\n".join(lines) + "\n"


def literal(value):
    escapes = {"\\": "\\\\", '"': '\\"', "\n": "\\n", "\t": "\\t", "\r": "\\r"}
    return '"' + "".join(
        escapes.get(c) or (f"\\u{{{ord(c):X}}}" if ord(c) < 0x20 or ord(c) == 0x7F else c) for c in value) + '"'


def render(tables):
    lines = [
        "// swift-format-ignore-file",
        "// Generated by Tools/strings.py from Localization/*.xcstrings. Do not edit.",
        "",
        "enum CatalogEntry: Sendable {",
        "    case text(String)",
        "    case plural([String: String])",
        "}",
        "",
        "enum GeneratedStrings {",
    ]
    for language in sorted(tables):
        lines.append(f"    static let {language}: [String: CatalogEntry] = [")
        for key, entry in sorted(tables[language].items()):
            if isinstance(entry, str):
                lines.append(f"        {literal(key)}: .text({literal(entry)}),")
            else:
                forms = ", ".join(f"{literal(f)}: {literal(entry[f])}" for f in PLURAL_FORMS[language])
                lines.append(f"        {literal(key)}: .plural([{forms}]),")
        lines.append("    ]")
    lines.append("}")
    return "\n".join(lines) + "\n"


def main(arguments):
    if arguments not in (["generate"], ["check"]):
        print(__doc__, file=sys.stderr)
        return 64
    try:
        tables = load()
        outputs = {OUTPUT: render(tables), UI_OUTPUT: render_ui_keys(tables)}
    except (CatalogError, OSError, KeyError, ValueError) as error:
        print(f"strings: {error}", file=sys.stderr)
        return 1
    if arguments == ["generate"]:
        for path, text in outputs.items():
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding="utf-8")
        return 0
    stale = [path.name for path, text in outputs.items()
             if not path.exists() or path.read_text(encoding="utf-8") != text]
    if stale:
        print(f"strings: {', '.join(stale)} is stale, run: python3 -I Tools/strings.py generate", file=sys.stderr)
        return 1
    print("String catalogs are complete, Strings.swift and UIKey.swift are up to date.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
