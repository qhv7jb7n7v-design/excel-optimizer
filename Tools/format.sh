#!/usr/bin/env bash
# Formats the code in place; `Tools/format.sh --lint` only checks (ADR-0005).
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "${1:-}" == "--lint" ]]; then
    swift format lint --strict --recursive Sources Tests App/Sources Package.swift
else
    swift format --in-place --recursive Sources Tests App/Sources Package.swift
fi
