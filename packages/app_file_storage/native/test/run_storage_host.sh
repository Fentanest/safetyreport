#!/bin/sh
set -eu
native_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
repo_dir=$(CDPATH= cd -- "$native_dir/../../.." && pwd)
output_dir="$repo_dir/.agent-runs/ios-s1"
mkdir -p "$output_dir"
xcrun --sdk macosx clang -std=c11 -Wall -Wextra -Werror -dynamiclib -fvisibility=hidden \
  "$native_dir/test/host_compat.c" -o "$output_dir/libsr_host_fixture.dylib.$$"
mv -f "$output_dir/libsr_host_fixture.dylib.$$" "$output_dir/libsr_host_fixture.dylib"
xcrun --sdk macosx clang -std=c11 -Wall -Wextra -Werror -dynamiclib \
  "$native_dir/test/fd_probe.c" -o "$output_dir/libsr_fd_probe.dylib.$$"
mv -f "$output_dir/libsr_fd_probe.dylib.$$" "$output_dir/libsr_fd_probe.dylib"
cd "$repo_dir"
if [ "$#" -eq 0 ]; then set -- test/storage; fi
# Fixtures use the canonical OS-provided temporary root. Descendant symlink
# rejection remains enabled; /var is an OS root alias on macOS, not a fixture.
ios_s1_tmp=$(CDPATH= cd -- "${TMPDIR:-/tmp}" && pwd -P)
TMPDIR="$ios_s1_tmp" IOS_S1_DARWIN_HOST=1 IOS_S1_HOST_CORE="$output_dir/libsr_host_fixture.dylib" \
  IOS_S1_FD_PROBE="$output_dir/libsr_fd_probe.dylib" \
  flutter test --no-pub --concurrency=2 --reporter json "$@"
