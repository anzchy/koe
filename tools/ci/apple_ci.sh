#!/bin/bash
# Actual platform gates; fixture tests of this script are not platform evidence.
set -euo pipefail
mode=${1:-}
fail() { printf 'BLOCKED: %s\n' "$1"; exit 78; }
case "$mode" in macos|ios|check-macos) ;; *) fail INVALID_APPLE_CHECK_MODE;; esac
[[ $(uname -s) == Darwin ]] || fail MACOS_RUNNER_REQUIRED
if [[ -n ${KOE_DEVELOPER_DIR:-} ]]; then export DEVELOPER_DIR="$KOE_DEVELOPER_DIR"; fi
os_version=$(sw_vers -productVersion 2>/dev/null) || fail MACOS_VERSION_UNAVAILABLE
[[ $os_version =~ ^26\.[0-9]+(\.[0-9]+)?$ ]] || fail EXACT_MACOS_26_REQUIRED
xcode_version=$(xcodebuild -version 2>/dev/null) || fail XCODE_VERSION_UNAVAILABLE
[[ $xcode_version =~ Xcode[[:space:]]+([0-9]+\.[0-9]+(\.[0-9]+)?) ]] || fail XCODE_VERSION_UNAVAILABLE
xcode_number=${BASH_REMATCH[1]}
mac_sdk=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null) || fail MACOS_SDK_UNAVAILABLE
[[ $mac_sdk =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || fail MACOS_SDK_UNAVAILABLE
[[ ${mac_sdk%%.*} -ge 26 ]] || fail MACOS_26_SDK_REQUIRED
swift_version=$(swift --version 2>/dev/null) || fail SWIFT_VERSION_UNAVAILABLE
[[ $swift_version =~ Swift[[:space:]]+version[[:space:]]+([0-9]+\.[0-9]+(\.[0-9]+)?) ]] || fail SWIFT_VERSION_UNAVAILABLE
swift_number=${BASH_REMATCH[1]}
[[ ${swift_number%%.*} -ge 6 ]] || fail SWIFT_6_REQUIRED
commit=$(git rev-parse HEAD 2>/dev/null) || fail COMMIT_UNAVAILABLE
[[ $commit =~ ^[a-f0-9]{40}$ ]] || fail COMMIT_UNAVAILABLE
printf 'schema=koe-apple-ci-v1\ncommit=%s\nmacOS=%s\nXcode=%s\nmacOS_SDK=%s\nSwift=%s\nmode=%s\n' "$commit" "$os_version" "$xcode_number" "$mac_sdk" "$swift_number" "$mode"
[[ $mode != check-macos ]] || exit 0
[[ -f apps/apple/KoeKit/Package.swift ]] || fail KOEKIT_NOT_INTEGRATED
scratch=$(mktemp -d "${TMPDIR:-/tmp}/koe-apple-ci.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
clean_env=(env -i "PATH=$PATH" "TMPDIR=$scratch" "MACOSX_DEPLOYMENT_TARGET=26.0" "CLANG_MODULE_CACHE_PATH=$scratch/modules" "SWIFTPM_MODULECACHE_OVERRIDE=$scratch/modules")
if [[ -n ${DEVELOPER_DIR:-} ]]; then clean_env+=("DEVELOPER_DIR=$DEVELOPER_DIR"); fi
common=(--disable-automatic-resolution --cache-path "$scratch/cache" --config-path "$scratch/config" --security-path "$scratch/security" -Xswiftc -swift-version -Xswiftc 6 -Xswiftc -strict-concurrency=complete)
run_captured() {
  label=$1; shift
  if ! "$@" >"$scratch/command.log" 2>&1; then printf 'FAIL: %s (compiler/test output withheld)\n' "$label"; exit 1; fi
  printf 'PASS: %s\n' "$label"
}
if [[ $mode == ios ]]; then
  ios_sdk=$(xcrun --sdk iphonesimulator --show-sdk-version 2>/dev/null) || fail IOS_SIMULATOR_SDK_UNAVAILABLE
  [[ $ios_sdk =~ ^26\.[0-9]+(\.[0-9]+)?$ ]] || fail EXACT_IOS_26_SIMULATOR_SDK_REQUIRED
  sdk_path=$(xcrun --sdk iphonesimulator --show-sdk-path 2>/dev/null) || fail IOS_SIMULATOR_SDK_UNAVAILABLE
  printf 'iOS_Simulator_SDK=%s\n' "$ios_sdk"
  run_captured shared-ios-compile "${clean_env[@]}" swift build --package-path apps/apple/KoeKit --triple arm64-apple-ios26.0-simulator --sdk "$sdk_path" --scratch-path "$scratch/ios" "${common[@]}"
else
  [[ -f apps/apple/KoeCLI/Package.swift ]] || fail KOECLI_NOT_INTEGRATED
  clean_env+=("SDKROOT=$(xcrun --sdk macosx --show-sdk-path)")
  run_captured shared-macos-build "${clean_env[@]}" swift build --package-path apps/apple/KoeKit "${common[@]}"
  run_captured shared-macos-tests "${clean_env[@]}" swift test --package-path apps/apple/KoeKit "${common[@]}"
  run_captured cli-macos-build "${clean_env[@]}" swift build --package-path apps/apple/KoeCLI "${common[@]}"
  run_captured cli-contract-replay "${clean_env[@]}" swift run --package-path apps/apple/KoeCLI KoeCLI contracts/p0/v1/receive.json
  # CLI output contains only the public synthetic contract's per-case results.
  cat "$scratch/command.log"
  bin_path=$("${clean_env[@]}" swift build --package-path apps/apple/KoeCLI --show-bin-path)
  mkdir "$scratch/no-python-path"
  run_captured cli-replay-without-python-path env -i "PATH=$scratch/no-python-path" "$bin_path/KoeCLI" contracts/p0/v1/receive.json
  cat "$scratch/command.log"
fi
