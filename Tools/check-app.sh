#!/usr/bin/env bash
# Design 1.7 §1.3, НФТ-6, -11: signature, Hardened Runtime, entitlements and content of the built app.
# Usage: Tools/check-app.sh [path to the .app]
set -euo pipefail
cd "$(dirname "$0")/.."

app=${1:-.build/xcode/Build/Products/Release/SheetSlim.app}
failed=0
fail() {
    echo "check-app: $1"
    failed=1
}

if [[ ! -d "$app" ]]; then
    echo "check-app: no app at $app (run Tools/build-app.sh)"
    exit 1
fi
binary="$app/Contents/MacOS/SheetSlim"

codesign --verify --strict --deep "$app" || fail "the signature does not verify"

details=$(codesign -dvvv "$app" 2>&1) || fail "the app is not signed"
flags=$(sed -nE 's/^CodeDirectory .* flags=0x[0-9a-f]+\(([^)]*)\).*$/\1/p' <<<"$details")
[[ ",$flags," == *",runtime,"* ]] || fail "no Hardened Runtime (flags: ${flags:-none})"
[[ ",$flags," == *",adhoc,"* ]] || fail "the signature is not ad-hoc (flags: ${flags:-none})"

# Exactly these keys and values: anything else, get-task-allow included, is an error. Events go to Excel only.
entitlements=$(codesign -d --entitlements - --xml "$app" 2>/dev/null) || entitlements=""
python3 -I -c '
import plistlib, sys

data = sys.stdin.buffer.read()
found = plistlib.loads(data) if data.strip() else {}
required = {
    "com.apple.security.app-sandbox": True,
    "com.apple.security.automation.apple-events": True,
    "com.apple.security.files.user-selected.read-write": True,
    "com.apple.security.temporary-exception.apple-events": ["com.microsoft.Excel"],
}
for key in sorted(required.keys() - found.keys()):
    print(f"check-app: missing entitlement {key}")
for key in sorted(found.keys() - required.keys()):
    print(f"check-app: entitlement {key} is not allowed")
for key in sorted(required.keys() & found.keys()):
    if found[key] != required[key]:
        print(f"check-app: entitlement {key} must be {required[key]}")
sys.exit(0 if found == required else 1)
' <<<"$entitlements" || failed=1

# The package products are linked statically: one executable and no other code in the bundle (design 1.7 §1.2).
for dir in Frameworks PlugIns XPCServices Helpers Library; do
    [[ ! -e "$app/Contents/$dir" ]] || fail "unexpected Contents/$dir"
done
while IFS= read -r file; do
    if [[ "$file" != "$binary" && "$(file -b "$file")" == *Mach-O* ]]; then fail "unexpected code: $file"; fi
done < <(find "$app" -type f)
[[ "$(lipo -archs "$binary")" == "arm64" ]] || fail "the executable is not arm64 only"

# НФТ-8: both languages, or AppKit does not localize the system menus.
for language in en ru; do
    [[ -f "$app/Contents/Resources/$language.lproj/InfoPlist.strings" ]] || fail "no $language.lproj"
    # without the reason macOS refuses the question to Excel and does not ask the user
    plutil -extract NSAppleEventsUsageDescription raw "$app/Contents/Resources/$language.lproj/InfoPlist.strings" \
        >/dev/null 2>&1 || fail "no NSAppleEventsUsageDescription in $language.lproj"
done

if [[ $failed -ne 0 ]]; then exit 1; fi
echo "check-app: $app"
echo "  signature: valid, flags: $flags"
echo "  entitlements: app-sandbox, files.user-selected.read-write, Apple events to com.microsoft.Excel only"
echo "  content: one arm64 executable, no nested code, en and ru"
