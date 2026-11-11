#!/bin/sh
set -eu
native_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
repo_dir=$(CDPATH= cd -- "$native_dir/../../.." && pwd)
output_dir="$repo_dir/.agent-runs/ios-s1"
mkdir -p "$output_dir"
xcrun --sdk macosx clang -std=c11 -Wall -Wextra -Werror -g \
  -fsanitize=address,undefined "$native_dir/test/storage_contract.c" \
  -o "$output_dir/storage-contract"
"$output_dir/storage-contract"
# Compile the exact production source against both SDK ABIs. Object compilation
# is not simulator/device execution or release/AOT symbol validation.
for target in x86_64-apple-ios15.0-simulator arm64-apple-ios15.0; do
  case "$target" in *simulator) sdk=iphonesimulator;; *) sdk=iphoneos;; esac
  xcrun --sdk "$sdk" clang -target "$target" \
    -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" \
    -std=c11 -Wall -Wextra -Werror -c "$native_dir/sr_storage.c" \
    -o "$output_dir/storage-$target.o"
  echo "PASS SDK object compile: $target (NOT runtime evidence)"
done
