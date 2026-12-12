#!/usr/bin/env bash
# swift test; on Command Line Tools without Xcode adds the Swift Testing macro plugin path (ADR-0005).
set -euo pipefail
cd "$(dirname "$0")/.."

args=()
clt=/Library/Developer/CommandLineTools
plugins="$clt/usr/lib/swift/host/plugins/testing"
if [[ "$(xcode-select -p 2>/dev/null || true)" == "$clt" && -d "$plugins" ]]; then
    args=(-Xswiftc -plugin-path -Xswiftc "$plugins")
fi

swift test ${args[@]+"${args[@]}"} "$@"
