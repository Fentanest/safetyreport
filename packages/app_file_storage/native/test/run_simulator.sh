#!/bin/sh
set -eu
test_device=${1:?booted simulator UUID required}
native_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
repo_dir=$(CDPATH= cd -- "$native_dir/../../.." && pwd)
output_dir="$repo_dir/.agent-runs/ios-s1"
mkdir -p "$output_dir"
xcrun --sdk iphonesimulator clang -target x86_64-apple-ios15.0-simulator \
  -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
  -std=c11 -Wall -Wextra -Werror "$native_dir/test/storage_contract.c" \
  -o "$output_dir/storage-contract-simulator"
# Independent simulator executable, NOT the sandboxed Flutter application.
xcrun simctl spawn "$test_device" "$output_dir/storage-contract-simulator"
