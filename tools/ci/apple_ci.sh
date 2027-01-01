#!/bin/bash
# Actual platform gates; fixture tests of this script are not platform evidence.
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1
mode=${1:-}
ci_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fail() { printf 'BLOCKED: %s\n' "$1"; exit 78; }
case "$mode" in macos|ios|check-macos|prepare) ;; *) fail INVALID_APPLE_CHECK_MODE;; esac
[[ $(uname -s) == Darwin ]] || fail MACOS_RUNNER_REQUIRED
if [[ -n ${KOE_DEVELOPER_DIR:-} ]]; then export DEVELOPER_DIR="$KOE_DEVELOPER_DIR"; fi
os_version=$(sw_vers -productVersion 2>/dev/null) || fail MACOS_VERSION_UNAVAILABLE
[[ $os_version =~ ^26\.[0-9]+(\.[0-9]+)?$ ]] || fail EXACT_MACOS_26_REQUIRED
xcode_version=$(xcodebuild -version 2>/dev/null) || fail XCODE_VERSION_UNAVAILABLE
[[ $xcode_version =~ Xcode[[:space:]]+([0-9]+\.[0-9]+(\.[0-9]+)?) ]] || fail XCODE_VERSION_UNAVAILABLE
xcode_number=${BASH_REMATCH[1]}
xcode_build=
if [[ $xcode_version =~ Build[[:space:]]version[[:space:]]([0-9]{2}[A-Z][0-9]{1,6}[a-z]?) ]]; then xcode_build=${BASH_REMATCH[1]}; fi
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
# Same rule as production_packages in verify_package_locks.py: KoeApp is
# optional only while its directory is absent.
packages=(KoeKit KoeCLI KoeProbe)
koe_app=apps/apple/KoeApp
if [[ -e $koe_app || -L $koe_app ]]; then
  [[ ! -L $koe_app && -f $koe_app/Package.swift && ! -L $koe_app/Package.swift ]] || fail KOE_APP_SOURCE_INCOMPLETE_OR_UNSAFE
  packages+=(KoeApp)
fi
scratch=$(mktemp -d "${TMPDIR:-/tmp}/koe-apple-ci.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
clean_env=(env -i "PATH=$PATH" "TMPDIR=$scratch" "MACOSX_DEPLOYMENT_TARGET=26.0" "CLANG_MODULE_CACHE_PATH=$scratch/modules" "SWIFTPM_MODULECACHE_OVERRIDE=$scratch/modules")
if [[ -n ${DEVELOPER_DIR:-} ]]; then clean_env+=("DEVELOPER_DIR=$DEVELOPER_DIR"); fi
common=(--disable-automatic-resolution --cache-path "$scratch/cache" --config-path "$scratch/config" --security-path "$scratch/security" -Xswiftc -swift-version -Xswiftc 6 -Xswiftc -strict-concurrency=complete)
run_captured() {
  label=$1; shift
  stage=check
  case "$label" in *dependency-prepare) stage=resolve;; *tests) stage=test;; *build|*compile) stage=build;; esac
  timing_options=(run --stage "$stage" --lane "$mode" --log "$scratch/command.log" --head "$commit" \
    --os "$os_version" --xcode "$xcode_number" --xcode-build "$xcode_build" --swift "$swift_number" --sdk "${ios_sdk:-$mac_sdk}")
  if [[ $label == cli-bin-path ]]; then timing_options+=(--stdout-log "$scratch/bin-path"); fi
  if python3 "$ci_dir/ci_timing.py" "${timing_options[@]}" -- "$@"; then
    :
  else
    command_code=$?
    printf 'FAIL: %s (compiler/test output withheld)\n' "$label"
    return "$command_code"
  fi
  printf 'PASS: %s\n' "$label"
}
if [[ $mode == ios ]]; then
  ios_sdk=$(xcrun --sdk iphonesimulator --show-sdk-version 2>/dev/null) || fail IOS_SIMULATOR_SDK_UNAVAILABLE
  [[ $ios_sdk =~ ^26\.[0-9]+(\.[0-9]+)?$ ]] || fail EXACT_IOS_26_SIMULATOR_SDK_REQUIRED
  sdk_path=$(xcrun --sdk iphonesimulator --show-sdk-path 2>/dev/null) || fail IOS_SIMULATOR_SDK_UNAVAILABLE
  printf 'iOS_Simulator_SDK=%s\n' "$ios_sdk"
fi
store_required=false
if python3 "$ci_dir/verify_package_locks.py" --repo . --requires-store >"$scratch/store-mode.log" 2>&1; then
  store_required=true
else
  store_code=$?
  [[ $store_code == 3 ]] || fail PACKAGE_REQUIREMENT_UNAVAILABLE
fi
# C1 resolves the real manifests into the same workspace/cache used by strict
# builds. Existing locks are verified before and after; never seeded/copied.
if [[ $store_required == true ]]; then
  python3 "$ci_dir/verify_package_locks.py" --repo . || fail PRODUCTION_PACKAGE_PIN_VERIFICATION_FAILED
  for package in "${packages[@]}"; do
    resolution=(swift package --package-path "apps/apple/$package" --cache-path "$scratch/cache" --config-path "$scratch/config" --security-path "$scratch/security")
    if [[ $mode == ios && $package == KoeKit ]]; then resolution+=(--scratch-path "$scratch/ios"); fi
    resolution+=(resolve)
    run_captured "$package-dependency-prepare" "${clean_env[@]}" "${resolution[@]}"
    python3 "$ci_dir/verify_package_locks.py" --repo . || fail PRODUCTION_PACKAGE_PIN_VERIFICATION_FAILED
  done
fi
[[ $mode != prepare ]] || exit 0
# C5's public cross-process tests need a freshly compiled host fixture.
# Legacy P1/C1 trees without that declared target remain compatible; a source
# marker without its declaration is a hard failure, never a silent skip.
retention_required=false
if python3 "$ci_dir/../../.agents/skills/koe-delegator/scripts/check.py" --repo . --requires-retention-helper >"$scratch/retention-mode.log" 2>&1; then
  retention_required=true
else
  retention_code=$?
  [[ $retention_code == 3 ]] || fail RETENTION_HELPER_REQUIREMENT_UNAVAILABLE
fi
if [[ $mode == ios ]]; then
  ios_build=(swift build --package-path apps/apple/KoeKit --triple arm64-apple-ios26.0-simulator --sdk "$sdk_path" --scratch-path "$scratch/ios")
  # Manifest host conditionals do not remove the helper for an iOS triple.
  # These two explicit targets cover all six current shared library targets.
  if [[ $retention_required == true ]]; then
    run_captured shared-ios-compile "${clean_env[@]}" "${ios_build[@]}" --target KoeTestSupport "${common[@]}"
  else
    run_captured shared-ios-compile "${clean_env[@]}" "${ios_build[@]}" "${common[@]}"
  fi
  if [[ $store_required == true ]]; then
    if [[ $retention_required == true ]]; then
      run_captured store-ios-compile "${clean_env[@]}" "${ios_build[@]}" --target KoeStore "${common[@]}"
    else
      run_captured store-ios-compile "${clean_env[@]}" "${ios_build[@]}" --product KoeStore "${common[@]}"
    fi
  fi
else
  [[ -f apps/apple/KoeCLI/Package.swift ]] || fail KOECLI_NOT_INTEGRATED
  # The retention query imports the bootstrap first. Once it has completed,
  # reject unsafe host inputs before a timed command fingerprints CI modules;
  # otherwise that generic fingerprint error would hide the exact host guard.
  pr46_support=apps/apple/KoeKit/Tests/KoeStoreTests/PR46RegressionSupport.swift
  pr46_host=apps/apple/KoeCLI/Tests/KoeCLITests/PR46FailureHost.swift
  verify_pr46_inputs() {
    [[ -f "$pr46_support" && ! -L "$pr46_support" && -f "$pr46_host" && ! -L "$pr46_host" ]] || fail PR46_HOST_SOURCE_INCOMPLETE_OR_UNSAFE
    [[ -f "$ci_dir/prepare_pr46_host.py" && ! -L "$ci_dir/prepare_pr46_host.py" ]] || fail PR46_HOST_BOOTSTRAP_REQUIRED
  }
  if [[ -e "$pr46_support" || -L "$pr46_support" || -e "$pr46_host" || -L "$pr46_host" ]]; then
    verify_pr46_inputs
  fi
  clean_env+=("SDKROOT=$(xcrun --sdk macosx --show-sdk-path)")
  # Build/replay independently before unit tests, so a failed test run cannot
  # hide the offending public contract case. Never print a raw replay log.
  run_captured cli-macos-build "${clean_env[@]}" swift build --package-path apps/apple/KoeCLI "${common[@]}"
  run_captured cli-bin-path "${clean_env[@]}" swift build --package-path apps/apple/KoeCLI --show-bin-path || fail CLI_BINARY_PATH_UNAVAILABLE
  bin_path=$(<"$scratch/bin-path")
  [[ $bin_path == /* && $bin_path != *$'\n'* && -x "$bin_path/KoeCLI" ]] || fail CLI_BINARY_PATH_INVALID
  failed=0
  replay() {
    label=$1; shift
    process_code=0
    python3 "$ci_dir/ci_timing.py" run --stage replay --lane "$mode" --log "$scratch/replay.log" \
      --head "$commit" --os "$os_version" --xcode "$xcode_number" --xcode-build "$xcode_build" --swift "$swift_number" --sdk "$mac_sdk" -- "$@" || process_code=$?
    if python3 "$ci_dir/replay_summary.py" --contract contracts/p0/v1/receive.json --log "$scratch/replay.log" --exit-code "$process_code"; then
      printf 'PASS: %s\n' "$label"
    else
      printf 'FAIL: %s (raw replay output withheld)\n' "$label"
      failed=1
    fi
  }
  replay cli-contract-replay "${clean_env[@]}" "$bin_path/KoeCLI" contracts/p0/v1/receive.json
  mkdir "$scratch/no-python-path"
  replay cli-replay-without-python-path env -i "PATH=$scratch/no-python-path" "$bin_path/KoeCLI" contracts/p0/v1/receive.json
  # Synthetic process tests require a fresh actual host, not an ignored
  # developer artifact. Preparation archives only its own marked prior output.
  # A failed resolve/pin/build is a prerequisite failure and full tests NEVER run.
  # Applicability belongs to the current checkout, not this installed script.
  # -L also detects dangling links: an incomplete/unsafe feature cannot pretend
  # to be an older checkout. The bootstrap retains deeper path/pin/owner checks.
  if [[ -e "$pr46_support" || -L "$pr46_support" || -e "$pr46_host" || -L "$pr46_host" ]]; then
    # Recheck immediately before executing the one genuine preparation command.
    verify_pr46_inputs
    run_captured pr46-host-build "${clean_env[@]}" python3 "$ci_dir/prepare_pr46_host.py" --repo . --build --logs "$scratch" --cache-path "$scratch/cache" --config-path "$scratch/config" --security-path "$scratch/security" || fail PR46_HOST_PREREQUISITE_FAILED
  fi
  if ! run_captured shared-macos-build "${clean_env[@]}" swift build --package-path apps/apple/KoeKit "${common[@]}"; then failed=1; fi
  if [[ $retention_required == true ]]; then
    # Keep C5's aggregate failure exit while the timer retains the actual compiler
    # exit. A failed prerequisite is fatal; no Kit/Store consumer may follow it.
    if ! run_captured retention-process-helper-build "${clean_env[@]}" swift build --package-path apps/apple/KoeKit --product RetentionProcessHarness "${common[@]}"; then
      exit 1
    fi
  fi
  # Fresh report directories prevent accepting stale or convenient receipts.
  mkdir "$scratch/shared-xunit" "$scratch/cli-xunit"
  bash "$ci_dir/clock_patterns.sh" 2>&1 || :
  for again in 1 2; do
    if run_captured "shared-macos-tests-again-$again" "${clean_env[@]}" swift test --package-path apps/apple/KoeKit "${common[@]}"; then echo "AGAIN $again fine"; else python3 "$ci_dir/crash_diagnosis.py" "$scratch/command.log" 2>&1 | head -120 || :; fi
  done
  if run_captured shared-macos-tests "${clean_env[@]}" swift test --package-path apps/apple/KoeKit "${common[@]}" --xunit-output "$scratch/shared-xunit/execution.xml"; then
    if [[ $store_required == true ]]; then
      if ! python3 "$ci_dir/verify_swift_execution.py" --log "$scratch/command.log" --xunit "$scratch/shared-xunit/execution.xml" --domain KoeStoreTests --domain KoeKitTests; then
        printf 'FAIL: shared-macos-test-products (raw output withheld)\n'
        failed=1
      fi
    fi
  else
    shared_exit=$?
    failed=1
    # Diagnosis only, never merged: the compiler errors, crashes and failed test names.
    python3 "$ci_dir/crash_diagnosis.py" "$scratch/command.log" 2>&1 | head -220 || :
    exit 1
    # Snapshot this failed command before CLI reuses command.log. The helper
    # emits only existing bounded diagnostics; its failure cannot replace ours.
    # Companion closed projection, while this exact failed command.log still
    # exists. It cannot alter shared_exit, failed, the original summary or CLI.
    realclock_diagnostics=
    if [[ -f "$ci_dir/shared_failure_summary.py" && ! -L "$ci_dir/shared_failure_summary.py" && -f "$ci_dir/realclock_observation.py" && ! -L "$ci_dir/realclock_observation.py" ]]; then
      realclock_diagnostics=$(python3 -B "$ci_dir/shared_failure_summary.py" --realclock --repo . --log "$(cd "$scratch" 2>/dev/null && pwd -P)/command.log" --head "$commit" --exit-code "$shared_exit" 2>/dev/null) || :
    fi
    if [[ -n $realclock_diagnostics ]]; then
      printf '%s\n' "$realclock_diagnostics"
    else
      printf 'KOE_REALCLOCK_SAFE {"schema":1,"checkoutHead":"%s","sourceHead":null,"status":"unavailable","reason":"UNAVAILABLE","window":null}\n' "$commit"
    fi
    shared_diagnostics=
    if [[ -f "$ci_dir/shared_failure_summary.py" && ! -L "$ci_dir/shared_failure_summary.py" ]]; then
      shared_diagnostics=$(python3 -B "$ci_dir/shared_failure_summary.py" --repo . --log "$(cd "$scratch" 2>/dev/null && pwd -P)/command.log" --head "$commit" --exit-code "$shared_exit" 2>/dev/null) || :
    fi
    if [[ -n $shared_diagnostics ]]; then
      printf '%s\n' "$shared_diagnostics"
    else
      printf '{"schema":1,"checkout_head":"%s","status":"unavailable","reason":"SHARED_FAILURE_DIAGNOSTICS_UNAVAILABLE","failures":[],"truncated":false}\n' "$commit"
    fi
  fi
  if ! run_captured cli-macos-tests "${clean_env[@]}" swift test --package-path apps/apple/KoeCLI "${common[@]}" --xunit-output "$scratch/cli-xunit/execution.xml"; then
    failed=1
  elif [[ $store_required == true ]] && ! python3 "$ci_dir/verify_swift_execution.py" --log "$scratch/command.log" --xunit "$scratch/cli-xunit/execution.xml" --domain KoeCLITests; then
    printf 'FAIL: cli-macos-test-domain (raw output withheld)\n'
    failed=1
  fi
  if [[ -d $koe_app ]]; then
    mkdir "$scratch/app-xunit"
    if ! run_captured koe-app-tests "${clean_env[@]}" swift test --package-path "$koe_app" "${common[@]}" --xunit-output "$scratch/app-xunit/execution.xml"; then
      failed=1
    elif ! python3 "$ci_dir/verify_swift_execution.py" --log "$scratch/command.log" --xunit "$scratch/app-xunit/execution.xml" --domain KoeAppTests; then
      printf 'FAIL: koe-app-test-domain (raw output withheld)\n'
      failed=1
    fi
  fi
  exit "$failed"
fi
