#!/bin/bash
# Builds koe for this Mac and signs it with the developer's own identity, so that
# the keychain recognises the App again after it was rebuilt. CI does not use this.
#
#   KOE_SIGN_IDENTITY='<name or SHA-1>' bash tools/build_signed_app.sh [Release|Debug]
#
# Without the variable, the first line of apps/apple/KoeApp/.signing.local is used.
# That file is ignored by git. The identity is never printed.
set -euo pipefail
usage() { echo "Usage: build_signed_app.sh [Release|Debug]" >&2; exit 64; }
[[ $# -le 1 ]] || usage
configuration=${1:-Release}
case "$configuration" in Release|Debug) ;; *) usage;; esac
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
app_source="$root/apps/apple/KoeApp"
identity=${KOE_SIGN_IDENTITY:-}
if [[ -z $identity && -f "$app_source/.signing.local" ]]; then
  IFS= read -r identity < "$app_source/.signing.local" || true
fi
identity=${identity%$'\r'} # the file may have been saved with Windows line ends
if [[ -z ${identity//[[:space:]]/} || $identity == - ]]; then
  echo "BLOCKED: no signing identity. Set KOE_SIGN_IDENTITY, or write the identity" >&2
  echo "on the first line of apps/apple/KoeApp/.signing.local (not tracked by git)." >&2
  exit 78
fi

output="$app_source/.build/signed"
mkdir -p "$output"
project=$(mktemp -d "$output/project.XXXXXX")
log="$project/build.log"
fail() { echo "FAIL: $1. See $log" >&2; exit 1; }

# The same project layout and unsigned build as the CI check.
xcodegen generate --spec "$root/apps/apple/project.yml" --project "$project" > "$log" 2>&1 || fail "project generation"
for name in KoeKit KoeProbe KoeApp; do
  if [[ -e "$project/$name" ]]; then mv "$project/$name" "$project/$name-generated"; fi
  ln -s "$root/apps/apple/$name" "$project/$name"
done
xcodebuild -project "$project/KoeProbe.xcodeproj" -scheme Koe -configuration "$configuration" \
  -destination platform=macOS -derivedDataPath "$output/derived" \
  build CODE_SIGNING_ALLOWED=NO ENABLE_DEBUG_DYLIB=NO >> "$log" 2>&1 || fail "build"

app="$output/derived/Build/Products/$configuration/koe.app"
# Every build gets its own number, and with it a different code hash.
plutil -replace CFBundleVersion -string "$(date +%Y%m%d%H%M%S)" "$app/Contents/Info.plist" >> "$log" 2>&1 || fail "build number"
codesign --force --timestamp=none --sign "$identity" "$app" >> "$log" 2>&1 || fail "signing"
codesign --verify --strict "$app" >> "$log" 2>&1 || fail "signature verification"
details=$(codesign --display --verbose=2 "$app" 2>&1) || fail "signature details"
# An ad-hoc or self-made signature has no team; the keychain would ask again after each build.
if grep -q '^TeamIdentifier=not set$' <<< "$details" || ! grep -q '^TeamIdentifier=' <<< "$details"; then
  fail "the identity has no developer team"
fi
echo "PASS: signed $configuration build"
echo "$app"
