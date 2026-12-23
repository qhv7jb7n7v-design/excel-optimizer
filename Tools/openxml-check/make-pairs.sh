#!/usr/bin/env bash
# Copies for the schema check: `xlopt optimize` with every confirmation over the fixtures that are written and
# over the open books. Runs where xlopt builds (macOS); the pairs are then read by openxml-check anywhere.
#
# Usage: Tools/openxml-check/make-pairs.sh <xlopt> <out folder, emptied first>
set -euo pipefail
cd "$(dirname "$0")/../.."
xlopt=$1
out=$2

# every case of WriteConfirmation, read from the code: a new one must not silently leave its operation out
confirmations=$(sed -n '/^public enum WriteConfirmation/,/static func/p' Sources/XLCore/Format.swift |
    sed -nE 's/^ *case ([a-zA-Z]+).*/\1/p' | paste -sd, -)
[[ "$confirmations" == *,* ]] || { echo "make-pairs: WriteConfirmation not found" >&2; exit 1; }

rm -rf "$out"
mkdir -p "$out"
: >"$out/pairs.tsv"

# a file, not a process substitution: it works with the bash 3.2 of macOS everywhere
find Tests/Fixtures/{RANGE-001,RANGE-002,RANGE-003,NAME-001,LINK-001,META-001,PKG-001,PKG-003} Tests/Corpus/public \
    -type f \( -name '*.xlsx' -o -name '*.xlsm' -o -name '*.xltx' -o -name '*.xltm' \) | LC_ALL=C sort >"$out/books.txt"

n=0 pairs=0 bad=0
while IFS= read -r book; do
    n=$((n + 1))
    extension=${book##*.}
    copy="$n-copy.$extension"
    code=0
    "$xlopt" optimize "$book" --out "$out/$copy" --confirm "$confirmations" >/dev/null 2>"$out/stderr.txt" || code=$?
    case $code in
        # 0 written or nothing to gain, 2 rejected, 4 not writable, 6 L1 or L2 refused: the last three are
        # expected of some fixtures and leave no copy
        0 | 2 | 4 | 6) ;;
        *)
            echo "make-pairs: exit $code for $book" >&2
            cat "$out/stderr.txt" >&2
            bad=$((bad + 1))
            ;;
    esac
    [[ -f "$out/$copy" ]] || continue
    cp "$book" "$out/$n-source.$extension"
    printf '%s\t%s\t%s\n' "$n-source.$extension" "$copy" "$book" >>"$out/pairs.tsv"
    pairs=$((pairs + 1))
done <"$out/books.txt"
rm -f "$out/stderr.txt" "$out/books.txt"

echo "make-pairs: $n books, $pairs copies, $bad unexpected exits (confirmations: $confirmations)"
[[ $bad -eq 0 ]]
