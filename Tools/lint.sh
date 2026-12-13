#!/usr/bin/env bash
# SwiftLint with correctness rules only (ADR-0005). Downloads the pinned portable binary (macOS).
set -euo pipefail
cd "$(dirname "$0")/.."

version=$(sed -n 's/^version=//p' Tools/swiftlint-version)
sha256=$(sed -n 's/^sha256=//p' Tools/swiftlint-version)
dir="Tools/.cache/swiftlint-$version"

if [[ ! -x "$dir/swiftlint" ]]; then
    mkdir -p "$dir"
    curl --fail --silent --show-error --location -o "$dir/portable_swiftlint.zip" \
        "https://github.com/realm/SwiftLint/releases/download/$version/portable_swiftlint.zip"
    echo "$sha256  $dir/portable_swiftlint.zip" | shasum -a 256 --check --quiet
    unzip -oq "$dir/portable_swiftlint.zip" swiftlint -d "$dir"
fi

# Without Xcode SwiftLint has to be told where SourceKit is.
clt=/Library/Developer/CommandLineTools
if [[ "$(xcode-select -p 2>/dev/null || true)" == "$clt" ]]; then export TOOLCHAIN_DIR=$clt; fi

"$dir/swiftlint" lint --strict --quiet --no-cache

disables=$({ grep -rE "swiftlint:disable" Sources App/Sources --include='*.swift' || true; } | wc -l | tr -d ' ')
echo "swiftlint:disable comments in Sources and App/Sources: $disables"

Tools/check-report-types.sh

python3 -I Tools/strings.py check
