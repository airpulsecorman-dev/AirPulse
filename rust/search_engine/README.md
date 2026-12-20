# AirPulse Rust search engine

The crate exports a versioned-by-symbol C ABI in `include/airpulse_search.h`.
The index owns UTF-8 IDs and lowercased title, artist, and album fields;
search returns IDs in library order. Inputs use explicit byte lengths and the
documented little-endian record format. Indexes and result handles must each be
destroyed exactly once by the caller.

The in-memory Rust catalog is exposed additively through the
`airpulse_catalog_v1_*` ABI. It owns Rust-only `Track`, `TrackId`, source, and
metadata models, supports CRUD, source-alias resolution, and atomic snapshot
synchronization, and reuses the search ABI's owner-scoped resource registry.
Track IDs are provisional for the in-memory catalog lifetime and are not
restart-stable identifiers. Source IDs include a source kind; identical text
from Android MediaStore, macOS file references, and the file picker therefore
remains distinct. The catalog is currently a shadow mirror: Dart remains the
source used by the UI and player, and catalog errors are reported without
blocking library operations.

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
| 1,000 songs | 286 us | 139 us | 51% lower latency |
| 5,000 songs | 1,400 us | 413 us | 71% lower latency |
| 10,000 songs | 2,811 us | 743 us | 74% lower latency |

These are local measurements, not cross-device guarantees. Rust index build
wall times were 12.4 ms, 10.0 ms, and 11.9 ms respectively; later updates took
4.6 ms, 10.4 ms, and 15.0 ms. The isolate's startup was 5.0 ms for the 1k
sample and 0.4-0.6 ms for subsequent instances in this run. Rust process RSS
deltas were approximately 7.0, 5.0, and 10.5 MiB; Dart's reference engine adds
no per-song index allocation. Process RSS deltas are noisy and not allocator-
isolated, so treat them as estimates.

The Dart reference's initial library attachment took 187 us, 7 us, and 11 us,
with later attachment/update calls at 8 us, 5 us, and 5 us; these are O(1)
references, not index construction. Median Rust search was 62 us, 288 us, and
582 us inside the C ABI, with 4 us, 10 us, and 13 us of worker conversion and
63 us, 76 us, and 85 us estimated for isolate messaging/transfer.
