#!/bin/zsh
set -euo pipefail
repo_dir=${0:A:h:h}
cd "$repo_dir"
sdk=$("$repo_dir/scripts/select-swift-sdk.sh")
if [[ -n $sdk ]]; then
  export SDKROOT=$sdk
  print -u2 "Building with $(basename "$SDKROOT"); the default SDK needs the SwiftUI macro plugin this toolchain does not include."
fi
swift build -Xswiftc -warnings-as-errors
"$repo_dir/scripts/check-release-consistency.sh"
python3 "$repo_dir/scripts/test-release-policy.py"
python3 "$repo_dir/scripts/test-update-signatures.py"
task_tmp_dir=$(mktemp -d)
trap 'rm -rf "$task_tmp_dir"' EXIT
(
  cd "$task_tmp_dir"
  # Use a windowless command so regressions cannot put a test window on another display.
  probe_status=0
  NUNCID_PROBE_DISPLAY_ID=invalid "$repo_dir/.build/debug/Nuncid" --permission-status >/dev/null 2>&1 || probe_status=$?
  if (( probe_status != 2 )); then
    print -u2 "Expected an invalid probe display to stop launch"
    exit 1
  fi
  "$repo_dir/.build/debug/Nuncid" --self-test
  "$repo_dir/.build/debug/Nuncid" --inspection-state-self-test
  pin_suite=$(uuidgen)
  "$repo_dir/.build/debug/Nuncid" --pin-context-self-test "$pin_suite"
  "$repo_dir/.build/debug/Nuncid" --pin-context-self-test "$pin_suite" --reopen-pin
  mkdir -p "$task_tmp_dir/home/Library/Preferences"
  HOME="$task_tmp_dir/home" CFFIXED_USER_HOME="$task_tmp_dir/home" \
    "$repo_dir/.build/debug/Nuncid" --settings-window-self-test -popup.restorePinned NO
)
print 'Nuncid build, self-tests and calendar release-policy tests passed'
