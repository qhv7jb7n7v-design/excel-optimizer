#!/usr/bin/env bash
# Builds the Release app, ad-hoc signed, with Xcode (design 1.7 §1). Arguments are passed on to xcodebuild.
set -euo pipefail
cd "$(dirname "$0")/.."

# The app must be built from the same dependency versions as the package (only the pins: originHash differs).
python3 -I - Package.resolved App/ExcelOptimizer.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved <<'PY'
import json, sys

root, app = (json.load(open(path))["pins"] for path in sys.argv[1:])
if root != app:
    sys.exit(f"{sys.argv[2]}: pins differ from Package.resolved; copy the changed pins over")
PY

derived=.build/xcode
# ARCHS on the command line reaches the package targets too, which ignore the setting of the project.
xcodebuild -project App/ExcelOptimizer.xcodeproj -scheme ExcelOptimizer -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" \
    -onlyUsePackageVersionsFromResolvedFile -quiet ARCHS=arm64 "$@" build

echo "Built $derived/Build/Products/Release/ExcelOptimizer.app"
