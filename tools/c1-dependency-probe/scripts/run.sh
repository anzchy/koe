#!/bin/bash
# Root/CI execution entry. No invocation by the preparing implementation agent.
set -euo pipefail
MODE=${1:?prepare|host|ios}
PYTHON=${PYTHON:-python3}
PKG=$(cd "$(dirname "$0")/.." && pwd -P)
LOCK="$PKG/Package.resolved"
case "$MODE" in prepare|host|ios) ;; *) exit 2 ;; esac
# New package-local scratch/cache/config/security directories for EVERY invocation.
mkdir -p "$PKG/.build/runs"
RUN=$(mktemp -d "$PKG/.build/runs/run.XXXXXX")
exec > >(tee "$RUN/output.log") 2>&1
printf 'mode=%s\n' "$MODE"
sw_vers
xcodebuild -version
swift --version
xcrun --sdk macosx --show-sdk-version
xcrun --sdk iphonesimulator --show-sdk-version
if [[ ${REQUIRE_26:-0} == 1 ]]; then
  [[ $(sw_vers -productVersion) == 26.* ]]
  [[ $(xcrun --sdk iphonesimulator --show-sdk-version) == 26.* ]]
fi
COMMON=(--package-path "$PKG" --scratch-path "$RUN/scratch" --cache-path "$RUN/cache" --config-path "$RUN/config" --security-path "$RUN/security" --disable-sandbox)
if [[ "$MODE" == prepare ]]; then
  # Do not overwrite or silently regenerate an already reviewed lock.
  [[ ! -e "$LOCK" ]]
  swift package "${COMMON[@]}" resolve
  "$PYTHON" -B "$PKG/scripts/verify_pin.py" "$LOCK" | tee "$RUN/pin.json"
  exit 0
fi
"$PYTHON" -B "$PKG/scripts/verify_pin.py" "$LOCK" > "$RUN/pin-before.json"
cp "$LOCK" "$RUN/Package.resolved.before"
# Explicit pre-resolution into a new empty cache, using the reviewed lock.
swift package "${COMMON[@]}" resolve
"$PYTHON" -B "$PKG/scripts/verify_pin.py" "$LOCK" > "$RUN/pin-after-resolve.json"
cmp "$RUN/pin-before.json" "$RUN/pin-after-resolve.json"
LOCKED=("${COMMON[@]}" --disable-automatic-resolution -Xswiftc -strict-concurrency=complete)
if [[ "$MODE" == host ]]; then
  swift test "${LOCKED[@]}"
  swift build "${LOCKED[@]}" --product C1GRDBProbeCLI
  BIN=$(swift build "${LOCKED[@]}" --show-bin-path)
  # Physical isolated temp root, no caller-provided data directories.
  DATA=$(mktemp -d /private/tmp/c1-grdb-synthetic.XXXXXX)
  chmod 700 "$DATA"
  "$BIN/C1GRDBProbeCLI" roundtrip --root "$DATA"
  # Keep synthetic DB for local inspection; never upload it.
  printf 'synthetic-root-retained=%s\n' "$DATA"
else
  SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
  # Only the library target: no executable, Process, simulator boot, or App launch.
  swift build "${LOCKED[@]}" --target C1GRDBProbe --triple arm64-apple-ios26.0-simulator --sdk "$SDK"
fi
"$PYTHON" -B "$PKG/scripts/verify_pin.py" "$LOCK" > "$RUN/pin-after-build.json"
cmp "$RUN/pin-before.json" "$RUN/pin-after-build.json"
printf 'completed=%s\n' "$MODE"
