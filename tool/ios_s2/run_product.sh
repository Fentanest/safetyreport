#!/bin/bash
# One merged product build/test stage: S2 auth3 + S5 native copy12. Caller owns /tmp/ios-heavy.lock and shuts down
# its simulator/releases the lock immediately on exit. Native host/session tests
# run in their own stages; do not hold this lock while editing or writing docs.
set -euo pipefail
export PATH="$HOME/.local/bin:$PATH"
TASK_LOG="$PWD/.agent-runs/ios-s2b"
# Protocol fixtures bind a synthetic UUID; keep this native-fixture simulator
# separate from ordinary app/Demo startup verification. Never rebind a real DB
# or erase its ledger to make a fixture look like production.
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
assert Path('/tmp/ios-heavy.lock/owner').read_text().strip(), 'acquire a stage lock and record its owner first'
subprocess.run(['/usr/local/bin/gh','--version'],check=True,capture_output=True,timeout=5)
PY
flutter build ios --simulator --debug --no-pub --config-only --target=integration_test/ios_auth_control_host.dart > "$TASK_LOG/configure-product.log" 2>&1
# New local pod sources need a regenerated source list even if the podspec hash is unchanged.
(cd ios && pod install --no-repo-update) > "$TASK_LOG/pods-product.log" 2>&1
python3 - <<'PY'
import subprocess
subprocess.run(['/usr/local/bin/gh','--version'],check=True,capture_output=True,timeout=5)
PY
SWIFTPM_MAX_CONCURRENT_OPERATIONS=2 xcodebuild -disableAutomaticPackageResolution -skipPackageUpdates -workspace ios/Runner.xcworkspace -scheme Runner -configuration Debug -sdk iphonesimulator -destination "platform=iOS Simulator,id=$TASK_SIM" -jobs 2 -parallel-testing-enabled NO -only-testing:RunnerTests/IOSAuthControlTests -only-testing:RunnerTests/IOSDocumentCopyTests "${TASK_SIGNING[@]}" FLUTTER_TARGET=integration_test/ios_auth_control_host.dart COMPILER_INDEX_STORE_ENABLE=NO test > "$TASK_LOG/product-xctest.log" 2>&1
python3 - <<'PY'
import subprocess
subprocess.run(['/usr/local/bin/gh','--version'],check=True,capture_output=True,timeout=5)
PY
