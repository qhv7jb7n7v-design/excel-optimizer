#!/usr/bin/env bash
# ADR-0004: import allow-list and target dependencies of XLPackage and XLCore. Runs on macOS and Linux.
set -euo pipefail
cd "$(dirname "$0")/.."

allowed="Foundation FoundationEssentials Synchronization Dispatch Crypto CXML CZlib CLibdeflate"
platform="Darwin Glibc Musl" # only inside Sources/<target>/Platform/
failed=0

check_target() {
    local target=$1 extra=$2 file line module
    while IFS= read -r file; do
        # every import, with any attributes, access level or kind: `@preconcurrency public import struct A.B`
        while IFS= read -r line; do
            module=$(sed -E 's/^.*(^|[^[:alnum:]_])import[[:space:]]+((typealias|struct|class|enum|protocol|let|var|func)[[:space:]]+)?([[:alnum:]_]+).*$/\4/' <<<"$line")
            if [[ " $allowed $extra " == *" $module "* ]]; then continue; fi
            if [[ " $platform " == *" $module "* && "$file" == "Sources/$target/Platform/"* ]]; then continue; fi
            echo "$file: import $module is not allowed in $target (ADR-0004)"
            failed=1
        done < <(grep -E '^[[:space:]]*((@[[:alnum:]_]+(\([^)]*\))?|public|package|internal|fileprivate|private)[[:space:]]+)*import[[:space:]]' "$file" || true)
    done < <(find "Sources/$target" -name '*.swift')
}

check_target XLPackage ""
check_target XLCore "XLPackage"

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
