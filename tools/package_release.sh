#!/bin/bash
# Builds the public package of koe: a Release app with an ad-hoc signature, in a zip,
# with its SHA-256. It never uses or looks for a signing identity. For the version on
# your own Mac use build_signed_app.sh, and do not publish that one.
#
#   bash tools/package_release.sh
#
# The result is apps/apple/KoeApp/.build/release/koe-VERSION/. That folder appears only
# after every check has passed. The unfinished.* folders hold logs and debug symbols,
# which contain local paths: do not share them.
#
# A zip and not a disk image: the check can read all of it without mounting anything,
# and Finder opens it with a double click.
set -euo pipefail
umask 022 # everybody on the other Mac must be able to run the app, whatever is set here
[[ $# -eq 0 ]] || { echo "Usage: package_release.sh" >&2; exit 64; }
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
check="$root/tools/ci/release_check.py"
version=$(python3 -B "$check" version) || { echo "FAIL: version. $version" >&2; exit 1; }
name="koe-$version"
release="$root/apps/apple/KoeApp/.build/release"
taken() { [[ -e "$release/$name" || -L "$release/$name" ]]; }
blocked() {
  echo "BLOCKED: a package for $version already exists. Move it away first:" >&2
  echo "$release/$name" >&2
  exit 73
}
if taken; then blocked; fi

mkdir -p "$release"
work=$(mktemp -d "$release/unfinished.XXXXXX")
project="$work/project"
log="$work/build.log"
mkdir "$project" "$work/ready" "$work/unpacked"
fail() { echo "FAIL: $1. No package was made. See $log" >&2; exit 1; }

# Where the package comes from.
commit=$(git -C "$root" rev-parse HEAD 2>> "$log") || fail "source commit"
changes=$(git -C "$root" status --porcelain 2>> "$log") || fail "source state"

# The repository's own checks of the source and the pinned dependency.
python3 -B "$root/tools/ci/credential_guard.py" >> "$log" 2>&1 || fail "credential check"
python3 -B "$root/tools/ci/swift_credential_guard.py" >> "$log" 2>&1 || fail "Swift credential check"
python3 -B "$check" source || fail "source check"

# The same project layout as the CI check, with an empty build folder.
xcodegen generate --spec "$root/apps/apple/project.yml" --project "$project" >> "$log" 2>&1 || fail "project generation"
for package in KoeKit KoeProbe KoeApp; do
  if [[ -e "$project/$package" ]]; then mv "$project/$package" "$project/$package-generated"; fi
  ln -s "$root/apps/apple/$package" "$project/$package"
done
xcodebuild -project "$project/KoeProbe.xcodeproj" -scheme Koe -configuration Release \
  -destination generic/platform=macOS -derivedDataPath "$work/derived" \
  build CODE_SIGNING_ALLOWED=NO ENABLE_DEBUG_DYLIB=NO ONLY_ACTIVE_ARCH=NO >> "$log" 2>&1 || fail "build"
python3 -B "$root/tools/ci/verify_package_locks.py" --repo "$root" \
  --project-lock "$project/KoeProbe.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" >> "$log" 2>&1 || fail "dependency lock"
python3 -B "$check" licenses "$work/derived/SourcePackages/checkouts" || fail "third-party licenses"

# Debug symbols hold the path of every source and object file. Removing them breaks the
# signature, so the app is signed afterwards.
app="$work/derived/Build/Products/Release/koe.app"
xcrun strip -S "$app/Contents/MacOS/koe" >> "$log" 2>&1 || fail "removing debug symbols"
# Copied files keep the permissions they had on this Mac, whatever the umask is.
{ find "$app" -type d -exec chmod 755 {} + && find "$app" -type f -exec chmod 644 {} + &&
  chmod 755 "$app/Contents/MacOS/koe"; } >> "$log" 2>&1 || fail "permissions"
codesign --force --sign - --timestamp=none "$app" >> "$log" 2>&1 || fail "ad-hoc signature"
codesign --verify --deep --strict "$app" >> "$log" 2>&1 || fail "signature verification"
python3 -B "$check" app "$app" || fail "app check"

# Without the .zip ending until it has passed. File attributes of this Mac stay out.
ditto -c -k --keepParent --norsrc --noextattr --noqtn --noacl "$app" "$work/unchecked" >> "$log" 2>&1 || fail "archive"
python3 -B "$check" archive "$work/unchecked" || fail "archive check"
ditto -x -k "$work/unchecked" "$work/unpacked" >> "$log" 2>&1 || fail "unpacking"
codesign --verify --deep --strict "$work/unpacked/koe.app" >> "$log" 2>&1 || fail "signature after unpacking"
python3 -B "$check" app "$work/unpacked/koe.app" || fail "app check after unpacking"

line=$(shasum -a 256 "$work/unchecked") || fail "SHA-256"
digest=${line%% *}
[[ $digest =~ ^[0-9a-f]{64}$ ]] || fail "SHA-256"
printf '%s  %s\n' "$digest" "$name-macos.zip" > "$work/digest"

# mkdir claims the name: it fails if anything has appeared there during the build. The
# rename then puts both files there at once. It can replace an empty folder only, and
# unlike mv it never moves into one. The files have their final names only in between.
mkdir "$release/$name" 2>> "$log" || { if taken; then blocked; fi; fail "publishing the folder"; }
withdraw() {
  mv "$work/ready/$name-macos.zip" "$work/unchecked" || true
  mv "$work/ready/$name-macos.zip.sha256" "$work/digest" || true
  rmdir "$release/$name" || true # only while it is empty
}
{ mv "$work/unchecked" "$work/ready/$name-macos.zip" && mv "$work/digest" "$work/ready/$name-macos.zip.sha256" &&
  python3 -B -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$work/ready" "$release/$name"; } >> "$log" 2>&1 ||
  { withdraw >> "$log" 2>&1; fail "publishing the folder"; }

echo "PASS: package $name-macos.zip"
echo "SHA-256: $digest"
echo "Source: $commit"
if [[ -n $changes ]]; then echo "NOTE: built with uncommitted changes, do not publish"; fi
echo "$release/$name"
