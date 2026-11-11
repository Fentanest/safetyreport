#!/bin/sh
set -eu
native_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
repo_dir=$(CDPATH= cd -- "$native_dir/../../.." && pwd)
output_dir="$repo_dir/.agent-runs/ios-s1"
mkdir -p "$output_dir"
xcrun --sdk macosx clang -std=c11 -Wall -Wextra -Werror -dynamiclib \
  -fvisibility=hidden "$native_dir/sr_storage.c" -o "$output_dir/libsr_storage.dylib"
dart --packages="$repo_dir/.dart_tool/package_config.json" \
  "$native_dir/test/dart_contract.dart" "$output_dir/libsr_storage.dylib"

dart --packages="$repo_dir/.dart_tool/package_config.json" \
  "$native_dir/test/dart_kernel_contract.dart" "$output_dir/libsr_storage.dylib"

dart --packages="$repo_dir/.dart_tool/package_config.json" \
  "$native_dir/test/dart_coordinator_contract.dart" "$output_dir/libsr_storage.dylib"

xcrun --sdk macosx clang -std=c11 -Wall -Wextra -Werror -dynamiclib \
  "$native_dir/test/fd_probe.c" -o "$output_dir/libsr_fd_probe.dylib"
dart --packages="$repo_dir/.dart_tool/package_config.json" \
  "$native_dir/test/dart_worker_recovery_contract.dart" \
  "$output_dir/libsr_storage.dylib" "$output_dir/libsr_fd_probe.dylib"
