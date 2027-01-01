#!/bin/bash
# Diagnosis only, never merged: compare the sleep patterns, then run the shared tests three times.
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/../.." && pwd); log=$(mktemp)
if [ -n "${KOE_DEVELOPER_DIR:-}" ]; then export DEVELOPER_DIR="$KOE_DEVELOPER_DIR"; fi
swift --version 2>&1 | head -2
bash "$here/clock_patterns.sh" 2>&1
flags=(--package-path "$root/apps/apple/KoeKit" -Xswiftc -swift-version -Xswiftc 6 -Xswiftc -strict-concurrency=complete)
for round in 1 2 3; do
  if swift test "${flags[@]}" > "$log" 2>&1; then echo "ROUND $round fine"; else echo "ROUND $round FAILED"; python3 "$here/crash_diagnosis.py" "$log" 2>&1 | head -120; fi
  grep -E "Test run with|Executed [0-9]+ tests" "$log"
done
echo REPEAT-END
