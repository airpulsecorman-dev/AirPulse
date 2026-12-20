#ifndef AIRPULSE_SEARCH_H
#define AIRPULSE_SEARCH_H

#include <stddef.h>
#include <stdint.h>

/*
 * Handles are monotonically allocated integer tokens. Zero is invalid.
 * Callbacks run synchronously, are never retained, and must not re-enter this
 * library. Owner destruction attempted from an active callback for that owner
 * is rejected with AIRPULSE_SEARCH_INVALID_ARGUMENT. Input callbacks must
 * initialize the full destination; output data is borrowed only for the
 * duration of its callback.
 */
typedef uint64_t AirpulseSearchIndex;
typedef uint64_t AirpulseSearchResults;

typedef int32_t (*AirpulseSearchCopyIntoBuffer)(uint8_t *destination,
                                                size_t length);
typedef int32_t (*AirpulseSearchCopyOutBytes)(const uint8_t *source,
                                              size_t length);
typedef int32_t (*AirpulseSearchReturnHandle)(AirpulseSearchResults results);

enum AirpulseSearchStatus {
  AIRPULSE_SEARCH_OK = 0,
  AIRPULSE_SEARCH_INVALID_ARGUMENT = 1,
  AIRPULSE_SEARCH_INVALID_UTF8 = 2,
  AIRPULSE_SEARCH_MALFORMED_INPUT = 3,
  AIRPULSE_SEARCH_PANIC = 4,
  AIRPULSE_SEARCH_CALLBACK_FAILED = 5
};

enum AirpulseCatalogStatus {
  AIRPULSE_CATALOG_ALREADY_EXISTS = 6,
  AIRPULSE_CATALOG_NOT_FOUND = 7,
  AIRPULSE_CATALOG_DUPLICATE_SOURCE = 8,
  AIRPULSE_CATALOG_INVALID_SOURCE = 9,
  /* Source lookup matched a shared alias owned by multiple tracks. */
  AIRPULSE_CATALOG_AMBIGUOUS_SOURCE = 10,
  /* A v1/v2 snapshot was applied, but its result callback failed. */
  AIRPULSE_CATALOG_SYNC_RESULT_DELIVERY_FAILED = 11,
  /* A v2 snapshot revision was not strictly newer than the accepted one. */
  AIRPULSE_CATALOG_STALE_REVISION = 12
};

AirpulseSearchIndex airpulse_search_index_create(void);
int32_t airpulse_search_index_destroy(AirpulseSearchIndex index);

/*
 * Owner-scoped resources can be reclaimed if their isolate exits
 * unexpectedly.
 */
uint64_t airpulse_search_owner_create(void);
AirpulseSearchIndex airpulse_search_index_create_for_owner(uint64_t owner_id);
int32_t airpulse_search_owner_destroy(uint64_t owner_id);

/*
 * Atomically replace the index using a little-endian binary payload:
 * u32 record count, then for every record four u32 byte lengths and their
 * UTF-8 bytes in order: id, title, artist, album.
 */
int32_t airpulse_search_index_replace(AirpulseSearchIndex index,
                                      size_t data_len,
                                      AirpulseSearchCopyIntoBuffer copy_data);

/* Empty queries return all IDs in library order. */
int32_t airpulse_search_index_search(AirpulseSearchIndex index,
                                     size_t query_len,
                                     AirpulseSearchCopyIntoBuffer copy_query,
                                     AirpulseSearchReturnHandle return_results);
size_t airpulse_search_results_count(AirpulseSearchResults results);
int32_t airpulse_search_results_id_copy(AirpulseSearchResults results,
                                        size_t position,
                                        AirpulseSearchCopyOutBytes copy_id);
int32_t airpulse_search_results_destroy(AirpulseSearchResults results);

/*
 * Catalog v1 is an in-memory shadow catalog. Track IDs are provisional and
 * valid only for the lifetime of the catalog; they are not persistence keys.
 * The owner retains responsibility for catalog lifetime and cleanup.
 *
 * A v1 track payload uses little-endian fields in this order:
 * u32 source kind, u32 source-id byte length, source-id UTF-8 bytes,
 * u32 alias count, then for each alias u32 source kind, u32 byte length,
 * and UTF-8 bytes; UTF-8 strings title, artist, album, and file reference,
 * each encoded as u32 byte length followed by bytes; i64 duration milliseconds,
 * i64 track number; u8 artwork-present (0/1) and optional length-prefixed
 * artwork reference; u8 date-added-present (0/1) and optional i64 epoch
 * milliseconds.
 *
 * Source kinds are 1=Android MediaStore, 2=macOS file reference,
 * 3=file picker, and 4=other. Source IDs are namespaced by source kind.
 * Callbacks are synchronous and not retained. Output bytes are borrowed only
 * during their callback. Count and ID outputs are fixed-width little-endian
 * bytes copied through the output callback.
 */
uint64_t airpulse_catalog_v1_create_for_owner(uint64_t owner_id);
int32_t airpulse_catalog_v1_destroy(uint64_t catalog);
int32_t airpulse_catalog_v1_insert_track(uint64_t catalog, size_t data_len,
                                         AirpulseSearchCopyIntoBuffer copy_data,
                                         AirpulseSearchCopyOutBytes copy_track_id);
int32_t airpulse_catalog_v1_update_track(uint64_t catalog, uint64_t track_id,
                                         size_t data_len,
                                         AirpulseSearchCopyIntoBuffer copy_data);
int32_t airpulse_catalog_v1_remove_track(uint64_t catalog, uint64_t track_id);
/* get_track returns a u64 track ID followed by the v1 track payload. */
int32_t airpulse_catalog_v1_get_track(uint64_t catalog, uint64_t track_id,
                                      AirpulseSearchCopyOutBytes copy_track);
/* get_all_tracks returns u32 count, then length-prefixed get_track records. */
int32_t airpulse_catalog_v1_get_all_tracks(
    uint64_t catalog, AirpulseSearchCopyOutBytes copy_tracks);
int32_t airpulse_catalog_v1_get_track_count(
    uint64_t catalog, AirpulseSearchCopyOutBytes copy_count);
int32_t airpulse_catalog_v1_clear_catalog(uint64_t catalog);
int32_t airpulse_catalog_v1_resolve_source_id(
    uint64_t catalog, uint32_t source_kind, size_t source_id_len,
    AirpulseSearchCopyIntoBuffer copy_source_id,
    AirpulseSearchCopyOutBytes copy_track_id);

/*
 * Atomically replace the catalog snapshot. data is u32 record count followed
 * by each v1 track payload prefixed by its u32 byte length. Primary source
 * identities must be unique. Aliases may be shared; an exact primary identity
 * takes precedence over aliases, and resolving a shared alias is ambiguous.
 * Existing IDs are preserved for matching primary source identities. The
 * output callback receives inserted, updated, and removed counts as three
 * little-endian u64 values. Deprecated legacy ABI retained for binary
 * compatibility: it has no revision ordering and cannot reject stale
 * snapshots. New consumers must use airpulse_catalog_v2_synchronize. Dart
 * uses v2 exclusively.
 */
int32_t airpulse_catalog_v1_synchronize(
    uint64_t catalog, size_t data_len,
    AirpulseSearchCopyIntoBuffer copy_data,
    AirpulseSearchCopyOutBytes copy_result);

/*
 * v2 has the same input snapshot format as v1 and additionally requires a
 * nonzero, strictly increasing revision for this catalog instance. A new
 * catalog starts at revision 0; after recreation, callers restart at revision
 * 1. Invalid snapshots and stale/duplicate revisions do not consume a
 * revision. The catalog lock covers revision validation and snapshot apply.
 * On success, the callback receives revision, inserted, updated, and removed
 * as four little-endian u64 values. Status 11 means the snapshot was applied
 * but the result callback failed; counts were not delivered. Status 12 means
 * the revision was stale and the snapshot was not applied.
 */
int32_t airpulse_catalog_v2_synchronize(
    uint64_t catalog, uint64_t revision, size_t data_len,
    AirpulseSearchCopyIntoBuffer copy_data,
    AirpulseSearchCopyOutBytes copy_result);

#endif
