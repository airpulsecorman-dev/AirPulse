# AirPulse Rust search engine

The crate exports a versioned-by-symbol C ABI in `include/airpulse_search.h`.
The index owns UTF-8 IDs and lowercased title, artist, and album fields;
search returns IDs in library order. Inputs use explicit byte lengths and the
documented little-endian record format. Indexes and result handles must each be
destroyed exactly once by the caller.

The Flutter FFI wrapper keeps the native index and library handle in a dedicated
isolate. Native calls are synchronous only inside that isolate. Android packages
four Flutter Android ABIs from the installed Android NDK; macOS builds a
universal arm64/x86_64 dylib for the app's `Frameworks` directory. Build scripts
use `rustup target add` for the required Rust targets and fail rather than
silently omit a native architecture.

Search remains case-insensitive substring matching via Unicode lowercase, with
no trimming, tokenization, accent folding, ranking, or result reordering. Empty
queries return every indexed ID. Dart's reference filter remains authoritative:
the provider only adopts native IDs when their mapped Song objects and order
exactly match the reference result.
