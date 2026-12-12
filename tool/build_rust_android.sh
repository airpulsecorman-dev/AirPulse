#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "Usage: $0 <android-ndk-dir> <output-jniLibs-dir> <min-sdk>" >&2
  exit 2
fi

ndk_dir="$1"
output_dir="$2"
api_level="$3"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
crate_dir="$repo_root/rust/search_engine"

case "$(uname -s)-$(uname -m)" in
  Darwin-arm64)
    if [[ -d "$ndk_dir/toolchains/llvm/prebuilt/darwin-arm64" ]]; then
      host_tag="darwin-arm64"
    else
      host_tag="darwin-x86_64"
    fi
    ;;
  Darwin-x86_64) host_tag="darwin-x86_64" ;;
  Linux-x86_64) host_tag="linux-x86_64" ;;
  *)
    echo "Unsupported Android NDK host: $(uname -s)-$(uname -m)" >&2
    exit 2
    ;;
esac

toolchain="$ndk_dir/toolchains/llvm/prebuilt/$host_tag"
if [[ ! -d "$toolchain" ]]; then
  echo "Android NDK toolchain not found: $toolchain" >&2
  exit 1
fi

mkdir -p "$output_dir"
cd "$crate_dir"

build_target() {
  local abi="$1"
  local target="$2"
  local linker="$3"
  local target_env

  rustup target add "$target"
  target_env="$(printf '%s' "$target" | tr '[:lower:]-' '[:upper:]_')"
  env "CARGO_TARGET_${target_env}_LINKER=$toolchain/bin/$linker" \
    cargo build --release --target "$target"
  mkdir -p "$output_dir/$abi"
  cp "target/$target/release/libairpulse_search.so" \
    "$output_dir/$abi/libairpulse_search.so"
}

build_target "arm64-v8a" "aarch64-linux-android" \
  "aarch64-linux-android${api_level}-clang"
build_target "armeabi-v7a" "armv7-linux-androideabi" \
  "armv7a-linux-androideabi${api_level}-clang"
build_target "x86" "i686-linux-android" "i686-linux-android${api_level}-clang"
build_target "x86_64" "x86_64-linux-android" \
  "x86_64-linux-android${api_level}-clang"
