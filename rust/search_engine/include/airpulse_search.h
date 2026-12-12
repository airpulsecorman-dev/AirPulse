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

#endif
