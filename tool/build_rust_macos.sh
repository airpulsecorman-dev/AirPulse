#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 <configuration> <app-frameworks-dir>" >&2
  exit 2
fi

configuration="$1"
frameworks_dir="$2"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
crate_dir="$repo_root/rust/search_engine"
profile="dev"
if [[ "$configuration" == "Release" || "$configuration" == "Profile" ]]; then
  profile="release"
fi

cd "$crate_dir"
target="aarch64-apple-darwin"
rustup target add "$target"
MACOSX_DEPLOYMENT_TARGET=10.15 cargo build \
  --profile "$profile" \
  --target "$target"

mkdir -p "$frameworks_dir"
if [[ "$profile" == "release" ]]; then
  output_suffix="release"
else
  output_suffix="debug"
fi

cp "target/$target/$output_suffix/libairpulse_search.dylib" \
  "$frameworks_dir/libairpulse_search.dylib"

if [[ "${CODE_SIGNING_ALLOWED:-NO}" == "YES" ]]; then
  signing_identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
  codesign --force --sign "$signing_identity" \
    "$frameworks_dir/libairpulse_search.dylib"
fi
