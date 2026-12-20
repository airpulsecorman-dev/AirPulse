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

The additive `airpulse_catalog_v2_synchronize` entry point accepts a nonzero,
strictly increasing revision. Revision 0 is the initial state of each newly
created catalog; the Dart service starts at revision 1. Validation and apply
are serialized under the catalog lock, and invalid or stale snapshots do not
consume a revision. Destroying and recreating the catalog resets the accepted
revision to 0, so its caller must start that instance at 1. The v1
synchronization entry point is deprecated and retained for binary
compatibility. It has no revision parameter and therefore cannot guarantee
revision ordering or reject an older snapshot. New consumers must use
`airpulse_catalog_v2_synchronize`; Dart binds to v2 exclusively. External v1
callers cannot be safely blocked without breaking the existing ABI.

Catalog status 10 means source resolution found a shared alias and is
ambiguous; exact primary identities still take precedence. Status 11 means
the snapshot was applied but its result callback failed, so counters were not
delivered. Status 12 means a v2 revision was stale and the snapshot was not
applied. The v2 success callback returns the accepted revision and three
counters; Dart models the applied-but-undelivered case separately and never
claims counter knowledge it did not receive. A worker failure while a sync is
in flight is represented as an unknown outcome rather than retried.

The worker processes FFI calls synchronously on its existing isolate. A native
call cannot be safely interrupted from Dart. `LibrarySearchService.close`
rejects new work immediately, allows an active catalog snapshot to settle, and
rejects its one coalesced pending snapshot. At the FFI engine boundary, calls
already sent to the worker are processed FIFO before its close command; calls
after close are rejected. An unexpected isolate exit settles pending syncs as
unknown when apply status cannot be known, and reclaims the owner's resources
after the native call has returned. Handles are not freed while FFI may still
use them, and owner cleanup is attempted once. Consequently, if a native call
itself never returns, close may also wait indefinitely; a timeout would not
constitute cancellation.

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

## Catalog V3 model (internal Rust only)

The additive `catalog` module contains an immutable V3 snapshot model and a
`CatalogPublisherV3`; it is not connected to the legacy catalog, the C ABI,
Dart/Flutter, or production search queries. The active value is an
`Arc<CatalogSnapshotV3>`. Readers clone the `Arc` under a short mutex and may
continue reading that old snapshot after a later publication. Writers are
serialized independently and publish only after candidate validation,
canonical comparison, revision checks, ID assignment, and index construction
all succeed.

V3 `SourceIdentity` equality and hashing use the existing source kind and
exact UTF-8 string value, without trimming, case folding, or Unicode
normalization. Empty identities are rejected, consistently with legacy
catalog validation. Tracks are stored in consecutive ordinal order beginning
at zero; primary identities must be unique, aliases must be unique within a
track, and aliases may be shared across tracks. Resolution gives an exact
primary match precedence over aliases and reports shared aliases as ambiguous.
The primary and alias indexes are built only from the validated candidate.

Each successful synchronization requires a strictly greater caller-supplied
`sync_revision`. `catalog_revision` starts at zero and increases once only
when canonical track content changes; alias order and internal TrackIds do not
affect canonical equality. TrackIds are allocated monotonically for new
primary identities, retained when that exact primary identity survives, and
never reused after removal. Validation/revision/ID errors leave the active
snapshot and allocator unchanged. Metadata rejects negative durations and
track numbers; V3 currently applies the existing 1,000,000-track and 256 MiB
catalog-data limits, and caps total aliases at 1,000,000.
Validation and index construction use fallible reservations for their
variable-sized buffers and copied identity strings; a reported reservation
failure leaves the published snapshot, revisions, and ID allocator unchanged.
This is not general out-of-memory recovery: caller-owned candidate allocations
and allocations such as the final `Arc` are not fallible through stable APIs.

This phase intentionally does not implement V3 ABI handles, FFI callbacks,
query operations, or Dart integration. V3 remains a separately callable Rust
model and does not change the legacy V1/V2 behavior.
