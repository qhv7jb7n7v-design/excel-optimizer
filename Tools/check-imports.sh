#!/usr/bin/env bash
# ADR-0004: import allow-list and target dependencies of XLPackage and XLCore. Design 1.7 §1: no UI frameworks in
# XLModules and XLReport, and an allow-list for the view models of the app. Runs on macOS and Linux.
set -euo pipefail
cd "$(dirname "$0")/.."

allowed="Foundation FoundationEssentials Synchronization Dispatch Crypto CXML CZlib CLibdeflate"
platform="Darwin Glibc Musl" # only inside Sources/<target>/Platform/
failed=0

# the modules a file imports: every import, with any attributes, access level or kind:
# `@preconcurrency public import struct A.B`
imports() {
    local line
    while IFS= read -r line; do
        sed -E 's/^.*(^|[^[:alnum:]_])import[[:space:]]+((typealias|struct|class|enum|protocol|let|var|func)[[:space:]]+)?([[:alnum:]_]+).*$/\4/' <<<"$line"
    done < <(grep -E '^[[:space:]]*((@[[:alnum:]_]+(\([^)]*\))?|public|package|internal|fileprivate|private)[[:space:]]+)*import[[:space:]]' "$1" || true)
}

check_target() {
    local target=$1 extra=$2 file module
    while IFS= read -r file; do
        while IFS= read -r module; do
            if [[ " $allowed $extra " == *" $module "* ]]; then continue; fi
            if [[ " $platform " == *" $module "* && "$file" == "Sources/$target/Platform/"* ]]; then continue; fi
            echo "$file: import $module is not allowed in $target (ADR-0004)"
            failed=1
        done < <(imports "$file")
    done < <(find "Sources/$target" -name '*.swift')
}

check_target XLPackage ""
check_target XLCore "XLPackage"

ui="SwiftUI SwiftUICore AppKit Cocoa UIKit Charts"
view_models="Foundation Observation XLPackage XLCore XLModules XLReport"

for dir in Sources/XLModules Sources/XLReport Sources/XLApp/Models; do
    if [[ ! -d "$dir" ]]; then
        echo "$dir: no such directory, the import check of design 1.7 needs it"
        failed=1
        continue
    fi
    while IFS= read -r file; do
        while IFS= read -r module; do
            if [[ "$dir" == Sources/XLApp/Models ]]; then
                [[ " $view_models " == *" $module "* ]] && continue
            else
                [[ " $ui " != *" $module "* ]] && continue
            fi
            echo "$file: import $module is not allowed in $dir (design 1.7 §1)"
            failed=1
        done < <(imports "$file")
    done < <(find "$dir" -name '*.swift')
done

# Design 2.6, section 7: the data never leaves the Mac. No network API anywhere in Sources/ and App/Sources/: the anonymizer's promise
# is kept by the code, not by a setting. (The import is checked above; these are the names of the APIs.)
# `Data(contentsOf:)` and its like load any URL, http too: files are read through `ReadOnlyFile`.
network='URLSession|NWConnection|NWListener|NWPathMonitor|CFNetwork|NSURLConnection|CFSocket|CFStream|NSStream|URLSessionWebSocketTask|WKWebView|AsyncImage|getaddrinfo'
loaders='([A-Z][[:alnum:]_]*(\.init)?|\.init)\([[:space:]]*contentsOf:'
while IFS= read -r hit; do
    echo "$hit: a network API is not allowed (design 2.6, section 7)"
    failed=1
done < <(grep -rnE "(^|[^[:alnum:]_])($network)([^[:alnum:]_]|$)|$loaders|^[[:space:]]*(@[[:alnum:]_]+[[:space:]]+)*((public|package|internal)[[:space:]]+)?import[[:space:]]+((struct|class|enum|protocol|func)[[:space:]]+)?(Network|CFNetwork|WebKit)([[:space:].]|$)" Sources App/Sources --include='*.swift' || true)

swift package dump-package | python3 -I -c '
import json, sys

allowed = {"XLPackage": {"CXML", "CZlib", "CLibdeflate", "Crypto"}}
allowed["XLCore"] = allowed["XLPackage"] | {"XLPackage"}
targets = {t["name"]: t for t in json.load(sys.stdin)["targets"]}
failed = False
for name, permitted in allowed.items():
    for dependency in targets[name]["dependencies"]:
        kind, value = next(iter(dependency.items()))
        if value[0] not in permitted:
            print(f"Package.swift: {name} must not depend on {value[0]} (ADR-0004)")
            failed = True
sys.exit(1 if failed else 0)
' || failed=1

if [[ $failed -ne 0 ]]; then exit 1; fi
echo "Imports and dependencies of XLPackage and XLCore are within ADR-0004."
echo "No network API in Sources and App/Sources (design 2.6)."
echo "No UI imports in XLModules, XLReport and the view models (design 1.7)."
