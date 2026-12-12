# AirPulse Rust search engine

The crate exports a versioned-by-symbol C ABI in `include/airpulse_search.h`.
The index owns UTF-8 IDs and lowercased title, artist, and album fields;
search returns IDs in library order. Inputs use explicit byte lengths and the
documented little-endian record format. Indexes and result handles must each be
destroyed exactly once by the caller.

The Flutter FFI wrapper keeps the native index and library handle in a dedicated
isolate. Native calls are synchronous only inside that isolate. Android packages
four Flutter Android ABIs from the installed Android NDK. The checked-in macOS
Xcode settings select `ARCHS=arm64`, so its build packages an arm64 dylib in the
app's `Frameworks` directory. Build scripts use `rustup target add` for the
required Rust targets and fail rather than silently omit a native architecture.

Search remains case-insensitive substring matching via Unicode lowercase, with
no trimming, tokenization, accent folding, ranking, or result reordering. Empty
queries return every indexed ID. Dart's reference filter remains authoritative:
the provider only adopts native IDs when their mapped Song objects and order
exactly match the reference result.

## Benchmark

Build the host Rust library, then run the opt-in Flutter benchmark:

```sh
cargo build --manifest-path rust/search_engine/Cargo.toml
flutter test \
  --dart-define=AIRPULSE_RUN_SEARCH_BENCHMARKS=true \
  --dart-define=AIRPULSE_RUST_LIBRARY="$PWD/rust/search_engine/target/debug/libairpulse_search.dylib" \
  test/library_search_benchmark_test.dart
```

The test uses the same deterministic 1k/5k/10k Song objects and query strings
for both engines. It reports startup separately, first index update, later
update, median search latency, process RSS deltas, time inside Rust FFI calls,
worker-side conversion, and the remaining isolate/transfer wall-time estimate.
The Dart reference attaches the existing library rather than constructing a
separate index, matching the current linear filter. RSS deltas are process-wide
and approximate, not allocator-isolated measurements.
