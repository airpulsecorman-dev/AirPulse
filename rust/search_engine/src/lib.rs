use std::collections::HashMap;
use std::ffi::c_void;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::slice;
use std::str;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

unsafe extern "C" {
    fn calloc(count: usize, size: usize) -> *mut c_void;
    fn free(pointer: *mut c_void);
}

const OK: i32 = 0;
const INVALID_ARGUMENT: i32 = 1;
const INVALID_UTF8: i32 = 2;
const MALFORMED_INPUT: i32 = 3;
const PANIC: i32 = 4;
const MAX_INDEX_BYTES: usize = 256 * 1024 * 1024;
const MAX_QUERY_BYTES: usize = 1024 * 1024;
const MAX_RECORDS: usize = 1_000_000;

static NEXT_OWNER_ID: AtomicU64 = AtomicU64::new(1);
static RESOURCES: OnceLock<Mutex<HashMap<usize, RegisteredResource>>> = OnceLock::new();

#[derive(Clone, Copy, PartialEq, Eq)]
enum ResourceKind {
    Index,
    Results,
    Buffer,
}

#[derive(Clone, Copy)]
struct RegisteredResource {
    owner_id: u64,
    kind: ResourceKind,
}

#[derive(Default)]
struct SearchIndex {
    records: Vec<SearchRecord>,
}

struct SearchRecord {
    id: String,
    title: String,
    artist: String,
    album: String,
}

struct SearchResults {
    ids: Vec<String>,
}

fn guarded<T>(fallback: T, operation: impl FnOnce() -> T) -> T {
    catch_unwind(AssertUnwindSafe(operation)).unwrap_or(fallback)
}

fn resources() -> &'static Mutex<HashMap<usize, RegisteredResource>> {
    RESOURCES.get_or_init(|| Mutex::new(HashMap::new()))
}

fn register_resource(owner_id: u64, address: usize, kind: ResourceKind) {
    resources()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .insert(address, RegisteredResource { owner_id, kind });
}

fn registered_owner(address: usize, kind: ResourceKind) -> Option<u64> {
    resources()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .get(&address)
        .filter(|resource| resource.kind == kind)
        .map(|resource| resource.owner_id)
}

fn unregister_resource(address: usize, kind: ResourceKind) -> Option<u64> {
    let mut resources = resources()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    if resources
        .get(&address)
        .is_some_and(|resource| resource.kind == kind)
    {
        resources.remove(&address).map(|resource| resource.owner_id)
    } else {
        None
    }
}

fn checked_slice<'a>(data: *const u8, len: usize, max_len: usize) -> Result<&'a [u8], i32> {
    if len > max_len || (len > 0 && data.is_null()) {
        return Err(INVALID_ARGUMENT);
    }
    if len == 0 {
        return Ok(&[]);
    }
    // The caller must provide a readable buffer for the full length.
    Ok(unsafe { slice::from_raw_parts(data, len) })
}

fn take_u32(bytes: &[u8], offset: &mut usize) -> Result<usize, i32> {
    let end = offset.checked_add(4).ok_or(MALFORMED_INPUT)?;
    let field = bytes.get(*offset..end).ok_or(MALFORMED_INPUT)?;
    *offset = end;
    Ok(u32::from_le_bytes(field.try_into().map_err(|_| MALFORMED_INPUT)?) as usize)
}

fn take_string(bytes: &[u8], offset: &mut usize) -> Result<String, i32> {
    let len = take_u32(bytes, offset)?;
    let end = offset.checked_add(len).ok_or(MALFORMED_INPUT)?;
    let field = bytes.get(*offset..end).ok_or(MALFORMED_INPUT)?;
    *offset = end;
    let value = str::from_utf8(field).map_err(|_| INVALID_UTF8)?;
    Ok(value.to_owned())
}

fn parse_records(bytes: &[u8]) -> Result<Vec<SearchRecord>, i32> {
    let mut offset = 0;
    let count = take_u32(bytes, &mut offset)?;
    if count > MAX_RECORDS {
        return Err(INVALID_ARGUMENT);
    }

    let mut records = Vec::with_capacity(count);
    for _ in 0..count {
        records.push(SearchRecord {
            id: take_string(bytes, &mut offset)?,
            title: take_string(bytes, &mut offset)?.to_lowercase(),
            artist: take_string(bytes, &mut offset)?.to_lowercase(),
            album: take_string(bytes, &mut offset)?.to_lowercase(),
        });
    }
    if offset != bytes.len() {
        return Err(MALFORMED_INPUT);
    }
    Ok(records)
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_index_create() -> *mut c_void {
    guarded(std::ptr::null_mut(), || {
        Box::into_raw(Box::<SearchIndex>::default()).cast()
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_owner_create() -> u64 {
    NEXT_OWNER_ID.fetch_add(1, Ordering::Relaxed)
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_index_create_for_owner(owner_id: u64) -> *mut c_void {
    guarded(std::ptr::null_mut(), || {
        if owner_id == 0 {
            return std::ptr::null_mut();
        }
        let mut index = Box::<SearchIndex>::default();
        let address = (&mut *index as *mut SearchIndex) as usize;
        register_resource(owner_id, address, ResourceKind::Index);
        Box::into_raw(index).cast()
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_owner_allocate_buffer(owner_id: u64, size: usize) -> *mut c_void {
    guarded(std::ptr::null_mut(), || {
        if owner_id == 0 || size == 0 {
            return std::ptr::null_mut();
        }
        let buffer = unsafe { calloc(1, size) };
        if buffer.is_null() {
            return std::ptr::null_mut();
        }
        register_resource(owner_id, buffer as usize, ResourceKind::Buffer);
        buffer
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_owner_release_buffer(owner_id: u64, buffer: *mut c_void) -> i32 {
    guarded(PANIC, || {
        if buffer.is_null() {
            return INVALID_ARGUMENT;
        }
        let address = buffer as usize;
        let mut resources = resources()
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let is_owned_buffer = resources.get(&address).is_some_and(|resource| {
            resource.owner_id == owner_id && resource.kind == ResourceKind::Buffer
        });
        if !is_owned_buffer {
            return INVALID_ARGUMENT;
        }
        resources.remove(&address);
        drop(resources);
        unsafe { free(buffer) };
        OK
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_owner_destroy(owner_id: u64) -> i32 {
    guarded(PANIC, || {
        let owned_resources = {
            let mut resources = resources()
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            let addresses: Vec<_> = resources
                .iter()
                .filter_map(|(address, resource)| {
                    (resource.owner_id == owner_id).then_some((*address, resource.kind))
                })
                .collect();
            for (address, _) in &addresses {
                resources.remove(address);
            }
            addresses
        };
        for (address, kind) in owned_resources {
            unsafe {
                match kind {
                    ResourceKind::Index => drop(Box::from_raw(address as *mut SearchIndex)),
                    ResourceKind::Results => drop(Box::from_raw(address as *mut SearchResults)),
                    ResourceKind::Buffer => free(address as *mut c_void),
                }
            }
        }
        OK
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_index_destroy(index: *mut c_void) -> i32 {
    guarded(PANIC, || {
        if index.is_null() {
            return INVALID_ARGUMENT;
        }
        unregister_resource(index as usize, ResourceKind::Index);
        // The caller must destroy a live handle exactly once.
        unsafe { drop(Box::from_raw(index.cast::<SearchIndex>())) };
        OK
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_index_replace(
    index: *mut c_void,
    data: *const u8,
    data_len: usize,
) -> i32 {
    guarded(PANIC, || {
        if index.is_null() {
            return INVALID_ARGUMENT;
        }
        let bytes = match checked_slice(data, data_len, MAX_INDEX_BYTES) {
            Ok(bytes) => bytes,
            Err(error) => return error,
        };
        let records = match parse_records(bytes) {
            Ok(records) => records,
            Err(error) => return error,
        };
        unsafe { &mut *index.cast::<SearchIndex>() }.records = records;
        OK
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_index_search(
    index: *mut c_void,
    query: *const u8,
    query_len: usize,
    out_results: *mut *mut c_void,
) -> i32 {
    guarded(PANIC, || {
        if index.is_null() || out_results.is_null() {
            return INVALID_ARGUMENT;
        }
        unsafe { *out_results = std::ptr::null_mut() };
        let query_bytes = match checked_slice(query, query_len, MAX_QUERY_BYTES) {
            Ok(bytes) => bytes,
            Err(error) => return error,
        };
        let query = match str::from_utf8(query_bytes) {
            Ok(query) => query.to_lowercase(),
            Err(_) => return INVALID_UTF8,
        };
        let owner_id = registered_owner(index as usize, ResourceKind::Index);
        let index = unsafe { &*index.cast::<SearchIndex>() };
        let ids = index
            .records
            .iter()
            .filter(|record| {
                query.is_empty()
                    || record.title.contains(&query)
                    || record.artist.contains(&query)
                    || record.album.contains(&query)
            })
            .map(|record| record.id.clone())
            .collect();
        let mut results = Box::new(SearchResults { ids });
        if let Some(owner_id) = owner_id {
            let address = (&mut *results as *mut SearchResults) as usize;
            register_resource(owner_id, address, ResourceKind::Results);
        }
        unsafe { *out_results = Box::into_raw(results).cast() };
        OK
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_results_count(results: *const c_void) -> usize {
    guarded(0, || {
        if results.is_null() {
            return 0;
        }
        unsafe { &*results.cast::<SearchResults>() }.ids.len()
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_results_id_at(
    results: *const c_void,
    position: usize,
    out_len: *mut usize,
) -> *const u8 {
    guarded(std::ptr::null(), || {
        if out_len.is_null() {
            return std::ptr::null();
        }
        unsafe { *out_len = 0 };
        if results.is_null() {
            return std::ptr::null();
        }
        let Some(id) = (unsafe { &*results.cast::<SearchResults>() })
            .ids
            .get(position)
        else {
            return std::ptr::null();
        };
        unsafe { *out_len = id.len() };
        id.as_ptr()
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_results_destroy(results: *mut c_void) -> i32 {
    guarded(PANIC, || {
        if results.is_null() {
            return INVALID_ARGUMENT;
        }
        unregister_resource(results as usize, ResourceKind::Results);
        // Result pointers belong to this library and must be destroyed once.
        unsafe { drop(Box::from_raw(results.cast::<SearchResults>())) };
        OK
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn encode(records: &[(&str, &str, &str, &str)]) -> Vec<u8> {
        let mut bytes = Vec::new();
        bytes.extend_from_slice(&(records.len() as u32).to_le_bytes());
        for record in records {
            for value in [record.0, record.1, record.2, record.3] {
                bytes.extend_from_slice(&(value.len() as u32).to_le_bytes());
                bytes.extend_from_slice(value.as_bytes());
            }
        }
        bytes
    }

    fn search(records: &[(&str, &str, &str, &str)], query: &str) -> Vec<String> {
        let index = SearchIndex {
            records: records
                .iter()
                .map(|(id, title, artist, album)| SearchRecord {
                    id: (*id).to_owned(),
                    title: title.to_lowercase(),
                    artist: artist.to_lowercase(),
                    album: album.to_lowercase(),
                })
                .collect(),
        };
        let query = query.to_lowercase();
        index
            .records
            .iter()
            .filter(|record| {
                query.is_empty()
                    || record.title.contains(&query)
                    || record.artist.contains(&query)
                    || record.album.contains(&query)
            })
            .map(|record| record.id.clone())
            .collect()
    }

    #[test]
    fn matches_title_artist_and_album() {
        let records = [
            ("1", "Blue Sky", "North", "Morning"),
            ("2", "Quiet", "Blue North", "Night"),
            ("3", "Other", "South", "Blue Sky"),
        ];
        assert_eq!(search(&records, "sky"), ["1", "3"]);
        assert_eq!(search(&records, "north"), ["1", "2"]);
        assert_eq!(search(&records, "morning"), ["1"]);
    }

    #[test]
    fn no_match_and_empty_query_follow_library_semantics() {
        let records = [
            ("1", "One", "Artist", "Album"),
            ("2", "Two", "Artist", "Album"),
        ];
        assert!(search(&records, "missing").is_empty());
        assert_eq!(search(&records, ""), ["1", "2"]);
    }

    #[test]
    fn matching_is_case_insensitive_without_accent_folding() {
        let records = [("1", "CAFÉ", "ÄRTIST", "東京")];
        assert_eq!(search(&records, "café"), ["1"]);
        assert_eq!(search(&records, "ärtist"), ["1"]);
        assert_eq!(search(&records, "cafe"), Vec::<String>::new());
        assert_eq!(search(&records, "東京"), ["1"]);
    }

    #[test]
    fn preserves_duplicate_matches_and_library_order() {
        let records = [
            ("later", "Echo", "A", "B"),
            ("first", "Echo", "A", "B"),
            ("later", "Echo", "A", "B"),
        ];
        assert_eq!(search(&records, "echo"), ["later", "first", "later"]);
    }

    #[test]
    fn index_lifecycle_and_ffi_inputs_are_checked() {
        assert_eq!(
            airpulse_search_index_destroy(std::ptr::null_mut()),
            INVALID_ARGUMENT
        );
        assert_eq!(
            airpulse_search_index_replace(std::ptr::null_mut(), std::ptr::null(), 0),
            INVALID_ARGUMENT
        );
        assert_eq!(
            airpulse_search_index_search(
                std::ptr::null_mut(),
                std::ptr::null(),
                0,
                std::ptr::null_mut()
            ),
            INVALID_ARGUMENT
        );

        let index = airpulse_search_index_create();
        assert!(!index.is_null());
        let malformed = [1, 0, 0, 0, 9, 0, 0, 0, b'x'];
        assert_eq!(
            airpulse_search_index_replace(index, malformed.as_ptr(), malformed.len()),
            MALFORMED_INPUT
        );
        let invalid_utf8 = [1, 0, 0, 0, 1, 0, 0, 0, 0xff];
        assert_eq!(
            airpulse_search_index_replace(index, invalid_utf8.as_ptr(), invalid_utf8.len()),
            INVALID_UTF8
        );
        assert_eq!(
            airpulse_search_index_replace(index, std::ptr::null(), 1),
            INVALID_ARGUMENT
        );
        let invalid_query = [0xff];
        let mut results = std::ptr::null_mut();
        assert_eq!(
            airpulse_search_index_search(
                index,
                invalid_query.as_ptr(),
                invalid_query.len(),
                &mut results
            ),
            INVALID_UTF8
        );
        assert!(results.is_null());
        assert_eq!(airpulse_search_index_destroy(index), OK);
    }

    #[test]
    fn ffi_results_are_owned_and_released_explicitly() {
        let index = airpulse_search_index_create();
        let records = encode(&[("song-1", "Café", "Artist", "Album")]);
        assert_eq!(
            airpulse_search_index_replace(index, records.as_ptr(), records.len()),
            OK
        );
        let query = "café".as_bytes();
        let mut results = std::ptr::null_mut();
        assert_eq!(
            airpulse_search_index_search(index, query.as_ptr(), query.len(), &mut results),
            OK
        );
        assert_eq!(airpulse_search_results_count(results), 1);
        let mut id_len = 0;
        let id = airpulse_search_results_id_at(results, 0, &mut id_len);
        assert_eq!(
            unsafe { str::from_utf8(slice::from_raw_parts(id, id_len)).unwrap() },
            "song-1"
        );
        assert_eq!(airpulse_search_results_destroy(results), OK);
        assert_eq!(airpulse_search_index_destroy(index), OK);
    }

    #[test]
    fn owner_cleanup_releases_registered_indexes_results_and_buffers() {
        let owner_id = airpulse_search_owner_create();
        let index = airpulse_search_index_create_for_owner(owner_id);
        assert!(!index.is_null());
        let buffer = airpulse_search_owner_allocate_buffer(owner_id, 16);
        assert!(!buffer.is_null());

        let records = encode(&[("song-1", "Café", "Artist", "Album")]);
        assert_eq!(
            airpulse_search_index_replace(index, records.as_ptr(), records.len()),
            OK
        );
        let query = "café".as_bytes();
        let mut results = std::ptr::null_mut();
        assert_eq!(
            airpulse_search_index_search(index, query.as_ptr(), query.len(), &mut results),
            OK
        );
        assert!(!results.is_null());

        let index_address = index as usize;
        let results_address = results as usize;
        let buffer_address = buffer as usize;
        assert_eq!(airpulse_search_owner_destroy(owner_id), OK);

        let resources = resources()
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        assert!(!resources.contains_key(&index_address));
        assert!(!resources.contains_key(&results_address));
        assert!(!resources.contains_key(&buffer_address));
        drop(resources);
        assert_eq!(airpulse_search_owner_destroy(owner_id), OK);
    }

    #[test]
    fn index_replacement_is_atomic_for_invalid_payloads() {
        let index = airpulse_search_index_create();
        let valid = encode(&[("song-1", "One", "Artist", "Album")]);
        assert_eq!(
            airpulse_search_index_replace(index, valid.as_ptr(), valid.len()),
            OK
        );
        let invalid = [0, 0, 0, 0, 1];
        assert_eq!(
            airpulse_search_index_replace(index, invalid.as_ptr(), invalid.len()),
            MALFORMED_INPUT
        );
        let query = "one".as_bytes();
        let mut results = std::ptr::null_mut();
        assert_eq!(
            airpulse_search_index_search(index, query.as_ptr(), query.len(), &mut results),
            OK
        );
        assert_eq!(airpulse_search_results_count(results), 1);
        assert_eq!(airpulse_search_results_destroy(results), OK);
        assert_eq!(airpulse_search_index_destroy(index), OK);
    }
}
