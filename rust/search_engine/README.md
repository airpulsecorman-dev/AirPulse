# AirPulse Rust search engine

The crate exports a versioned-by-symbol C ABI in `include/airpulse_search.h`.
The index owns UTF-8 IDs and lowercased title, artist, and album fields;
search returns IDs in library order. Inputs use explicit byte lengths and the
documented little-endian record format. Indexes and result handles must each be
destroyed exactly once by the caller.

The Flutter FFI wrapper keeps the native index and library handle in a dedicated
isolate. Native calls are synchronous only inside that isolate. Android packages
the three ABIs present in the project's Flutter APKs (`arm64-v8a`,
`armeabi-v7a`, and `x86_64`) from the installed Android NDK. The checked-in
macOS Xcode settings select `ARCHS=arm64`, so its build packages an arm64 dylib
in the app's `Frameworks` directory. `rust-toolchain.toml` pins Rust 1.100.0;
build scripts use `rustup target add` and fail rather than silently omit a
native architecture.

Search remains case-insensitive substring matching via Unicode lowercase, with
no trimming, tokenization, accent folding, ranking, or result reordering. Empty
queries return every indexed ID. Dart's reference filter remains authoritative:
the provider only adopts native IDs when their mapped Song objects and order
exactly match the reference result.

## Benchmark

Build the host Rust library, then run the opt-in Flutter benchmark:

```sh
(cd rust/search_engine && cargo build --release)
flutter test \
  --dart-define=AIRPULSE_RUN_SEARCH_BENCHMARKS=true \
  --dart-define=AIRPULSE_RUST_LIBRARY="$PWD/rust/search_engine/target/release/libairpulse_search.dylib" \
  test/library_search_benchmark_test.dart
```

The test uses the same deterministic 1k/5k/10k Song objects and query strings
for both engines. It reports startup separately, first index update, later
update, median search latency, process RSS deltas, time inside Rust FFI calls,
worker-side conversion, and the remaining isolate/transfer wall-time estimate.
The Dart reference attaches the existing library rather than constructing a
separate index, matching the current linear filter. RSS deltas are process-wide
and approximate, not allocator-isolated measurements.

On the current Apple Silicon host (Flutter 3.44 / Dart 3.12 JIT test runner,
Rust 1.100.0 release library), the recorded median warm-search results were:

| Library | Dart reference | Rust FFI + isolate | Rust vs Dart |
| ---: | ---: | ---: | ---: |
| 1,000 songs | 283 us | 149 us | 47% lower latency |
| 5,000 songs | 1,368 us | 385 us | 72% lower latency |
| 10,000 songs | 2,919 us | 742 us | 75% lower latency |

These are local measurements, not cross-device guarantees. Rust index build
wall times were 12.4 ms, 9.9 ms, and 12.1 ms respectively; later updates took
4.3 ms, 8.0 ms, and 16.1 ms. The FFI isolate's first startup was 292 ms in the
run (subsequent worker starts were about 0.5 ms). Process RSS deltas were noisy
and are reported by the benchmark rather than treated as reliable per-index
memory values.
