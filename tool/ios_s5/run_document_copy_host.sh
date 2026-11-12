#!/bin/sh
set -eu
repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$repo_dir"
mkdir -p .agent-runs/ios-s5-rv
while ! mkdir /tmp/ios-heavy.lock 2>/dev/null; do sleep 30; done
printf 'sol-ios-s5-native %s %s\n' "$$" "$(date)" > /tmp/ios-heavy.lock/owner
trap 'rm -f /tmp/ios-heavy.lock/owner; rmdir /tmp/ios-heavy.lock' EXIT
python3 -c 'import subprocess; subprocess.run(["/usr/local/bin/gh","--version"],timeout=5,check=True)'
xcrun --sdk macosx clang -fobjc-arc -fmodules -Wall -Wextra -Werror -Wno-deprecated-declarations -Wno-nullability-completeness -framework Foundation packages/app_file_storage/ios/Classes/IOSDocumentCopy.m tool/ios_s5/document_copy_host.m -o .agent-runs/ios-s5-rv/copy_host
.agent-runs/ios-s5-rv/copy_host
python3 -c 'import subprocess; subprocess.run(["/usr/local/bin/gh","--version"],timeout=5,check=True)'
