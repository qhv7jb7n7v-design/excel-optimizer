#!/usr/bin/env bash
# Design 1.5 §2.3: a report holds no Set and no dictionary — their order depends on the hash seed of the process.
# Looks at stored properties of the files whose types end up in JSON. Opportunity.swift is not one of them yet.
set -euo pipefail
cd "$(dirname "$0")/.."

files=(Sources/XLCore/Report/*.swift)
files+=(Sources/XLCore/{Results,Findings,Format,Identifiers,Observed,Redaction}.swift)
while IFS= read -r file; do files+=("$file"); done < <(find Sources/XLModules -name 'Report*.swift' -o -name '*Report.swift')

# a `let` or `var` that is not computed (no "{" on the line), typed Set<…> or [Key: Value]
if grep -nE '^[[:space:]]*((public|package|internal|private|fileprivate)(\(set\))?[[:space:]]+)*(let|var)[[:space:]]+[^=({]*:[^={]*(Set<|Dictionary<|\[[^][]*:)[^{]*$' "${files[@]}"; then
    echo "Report types must not store a Set or a dictionary (design 1.5 §2.3)."
    exit 1
fi
echo "Report types store no Set and no dictionary."
