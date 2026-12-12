#ifndef AIRPULSE_SEARCH_H
#define AIRPULSE_SEARCH_H

#include <stddef.h>
#include <stdint.h>

/*
 * Stable C ABI. Non-null handles must be live objects returned by create.
 * Input pointers must address readable buffers of their supplied lengths.
 * Result ID pointers remain valid only until the owning result is destroyed.
 */
typedef struct AirpulseSearchIndex AirpulseSearchIndex;
typedef struct AirpulseSearchResults AirpulseSearchResults;

enum AirpulseSearchStatus {
  AIRPULSE_SEARCH_OK = 0,
  AIRPULSE_SEARCH_INVALID_ARGUMENT = 1,
  AIRPULSE_SEARCH_INVALID_UTF8 = 2,
  AIRPULSE_SEARCH_MALFORMED_INPUT = 3,
  AIRPULSE_SEARCH_PANIC = 4
};

AirpulseSearchIndex *airpulse_search_index_create(void);
int32_t airpulse_search_index_destroy(AirpulseSearchIndex *index);

/*
 * Owner-scoped resources can be reclaimed if their isolate exits
 * unexpectedly.
 */
uint64_t airpulse_search_owner_create(void);
AirpulseSearchIndex *airpulse_search_index_create_for_owner(uint64_t owner_id);
void *airpulse_search_owner_allocate_buffer(uint64_t owner_id, size_t size);
int32_t airpulse_search_owner_release_buffer(uint64_t owner_id, void *buffer);
int32_t airpulse_search_owner_destroy(uint64_t owner_id);

/*
 * Atomically replace the index using a little-endian binary payload:
 * u32 record count, then for every record four u32 byte lengths and their
 * UTF-8 bytes in order: id, title, artist, album.
 */
int32_t airpulse_search_index_replace(AirpulseSearchIndex *index,
                                      const uint8_t *data, size_t data_len);

/* Empty queries return all IDs in library order. */
int32_t airpulse_search_index_search(AirpulseSearchIndex *index,
                                     const uint8_t *query, size_t query_len,
                                     AirpulseSearchResults **out_results);
size_t airpulse_search_results_count(const AirpulseSearchResults *results);
const uint8_t *airpulse_search_results_id_at(
    const AirpulseSearchResults *results, size_t position, size_t *out_len);
int32_t airpulse_search_results_destroy(AirpulseSearchResults *results);

#endif
