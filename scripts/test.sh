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
  # Fail before app setup. The invalid display also blocks the old probe paths.
  NUNCID_PROBE_DISPLAY_ID=invalid python3 - "$repo_dir/.build/debug/Nuncid" <<'CHECK'
import subprocess, sys
for args in (["--ocr-probe"], ["--resolve-probe"], ["--resolve-probe", "SAMPLE-42"],
             ["--capture-live"], ["--self-test", "--capture-live"]):
    result = subprocess.run([sys.argv[1], *args], capture_output=True, timeout=10)
    if (result.returncode != 64 or result.stdout or
            result.stderr != b"Live content probes were retired. Use --self-test with synthetic data.\n"):
        raise SystemExit("Expected a retired probe to stop before application setup")
print("Retired content probes stopped before application setup")
CHECK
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
