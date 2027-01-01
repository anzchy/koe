#!/bin/bash
# Diagnosis only, never merged.
here=$(cd "$(dirname "$0")" && pwd); out=$(mktemp -d)
for level in -Onone -O; do
  swiftc -swift-version 6 -parse-as-library $level "$here/clock_patterns.swift" -o "$out/p$level" 2>&1 | grep error: | head -5
  for p in default-clock default-task direct injected-actor pause-task pause-clock; do
    r=$("$out/p$level" $p 2>&1 | tail -1 | cut -c1-120); echo "PATTERN $level $p: ${r:-no output, the process died}"
  done
done
