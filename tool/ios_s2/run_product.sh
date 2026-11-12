#!/bin/bash
# Caller owns /tmp/ios-heavy.lock. This script never acquires another lock.
set -euo pipefail
export PATH="$HOME/.local/bin:$PATH"
TASK_LOG="$PWD/.agent-runs/ios-s2b"
TASK_SIM=9AB2D095-951B-4309-96C5-948DA2F605CC
TASK_SIGNING=(CODE_SIGNING_ALLOWED=NO)
if [[ "${1:-}" == "--simulator-adhoc" ]]; then
  # Approved Debug Simulator-only exception. No team/profile/device settings.
  mkdir -p "$TASK_LOG"
  cat > "$TASK_LOG/simulator.entitlements" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>application-identifier</key><string>com.fentanest.mysafetyreport</string>
  <key>keychain-access-groups</key><array><string>com.fentanest.mysafetyreport</string></array>
  <key>get-task-allow</key><true/>
</dict></plist>
PLIST
  TASK_SIGNING=(CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO "CODE_SIGN_ENTITLEMENTS=$TASK_LOG/simulator.entitlements")
fi
python3 - <<'PY'
from pathlib import Path
import subprocess
assert Path('/tmp/ios-heavy.lock/owner').read_text().startswith('sol-ios-s2 ')
subprocess.run(['/usr/local/bin/gh','--version'],check=True,capture_output=True,timeout=5)
PY
echo "sol-ios-s2 $$ $(date)" > /tmp/ios-heavy.lock/owner
python3 test/native/ios_campaign/run.py > "$TASK_LOG/campaign-host-final.log" 2>&1
flutter test --no-pub --concurrency=2 test/native/ios_campaign/session_flow.dart > "$TASK_LOG/native-session-flow.log" 2>&1
python3 - <<'PY'
import subprocess
subprocess.run(['/usr/local/bin/gh','--version'],check=True,capture_output=True,timeout=5)
PY
flutter build ios --simulator --debug --no-pub --config-only --target=integration_test/ios_auth_control_host.dart > "$TASK_LOG/configure-product.log" 2>&1
python3 - <<'PY'
import subprocess
subprocess.run(['/usr/local/bin/gh','--version'],check=True,capture_output=True,timeout=5)
PY
TASK_STATE=$(xcrun simctl list devices booted)
if [[ "$TASK_STATE" != *"$TASK_SIM"* ]]; then
  xcrun simctl boot "$TASK_SIM"
fi
xcrun simctl bootstatus "$TASK_SIM" -b > "$TASK_LOG/simulator-boot.log" 2>&1
# Boot and package planning have independent process pools. Let boot settle.
python3 - <<'PYWAIT'
import os, subprocess, time
while os.getloadavg()[0] >= 8:
    subprocess.run(['/usr/local/bin/gh','--version'],check=True,capture_output=True,timeout=5)
    time.sleep(10)
PYWAIT
SWIFTPM_MAX_CONCURRENT_OPERATIONS=2 xcodebuild -disableAutomaticPackageResolution -skipPackageUpdates -workspace ios/Runner.xcworkspace -scheme Runner -configuration Debug -sdk iphonesimulator -destination "platform=iOS Simulator,id=$TASK_SIM" -jobs 2 -parallel-testing-enabled NO -only-testing:RunnerTests/IOSAuthControlTests "${TASK_SIGNING[@]}" FLUTTER_TARGET=integration_test/ios_auth_control_host.dart COMPILER_INDEX_STORE_ENABLE=NO test > "$TASK_LOG/product-xctest.log" 2>&1
python3 - <<'PY'
import subprocess
subprocess.run(['/usr/local/bin/gh','--version'],check=True,capture_output=True,timeout=5)
PY
