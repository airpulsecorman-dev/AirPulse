use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::str;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, RwLock};

pub mod catalog;

pub use catalog::{
    Catalog, CatalogError, CatalogSyncResult, NewTrack, SourceId, SourceKind, Track, TrackId,
    TrackMetadata, TrackSource,
};

const OK: i32 = 0;
const INVALID_ARGUMENT: i32 = 1;
const INVALID_UTF8: i32 = 2;
const MALFORMED_INPUT: i32 = 3;
const PANIC: i32 = 4;
const CALLBACK_FAILED: i32 = 5;
const CATALOG_ALREADY_EXISTS: i32 = 6;
const CATALOG_NOT_FOUND: i32 = 7;
const CATALOG_DUPLICATE_SOURCE: i32 = 8;
const CATALOG_INVALID_SOURCE: i32 = 9;
const CATALOG_AMBIGUOUS_SOURCE: i32 = 10;
const CATALOG_SYNC_RESULT_DELIVERY_FAILED: i32 = 11;
const CATALOG_STALE_REVISION: i32 = 12;
const MAX_INDEX_BYTES: usize = 256 * 1024 * 1024;
const MAX_CATALOG_BYTES: usize = 256 * 1024 * 1024;
const MAX_QUERY_BYTES: usize = 1024 * 1024;
const MAX_RECORDS: usize = 1_000_000;

static NEXT_OWNER_ID: AtomicU64 = AtomicU64::new(1);
static NEXT_RESOURCE_ID: AtomicU64 = AtomicU64::new(1);
static REGISTRY: OnceLock<Mutex<Registry>> = OnceLock::new();

thread_local! {
    static ACTIVE_CALLBACK_OWNERS: RefCell<Vec<u64>> = const { RefCell::new(Vec::new()) };
}

struct CallbackScope(u64);

impl CallbackScope {
    fn enter(owner_id: u64) -> Self {
        ACTIVE_CALLBACK_OWNERS.with(|owners| owners.borrow_mut().push(owner_id));
        Self(owner_id)
    }
}

impl Drop for CallbackScope {
    fn drop(&mut self) {
        ACTIVE_CALLBACK_OWNERS.with(|owners| {
            let popped = owners.borrow_mut().pop();
            debug_assert_eq!(popped, Some(self.0));
        });
    }
}

fn callback_is_active_for(owner_id: u64) -> bool {
    ACTIVE_CALLBACK_OWNERS.with(|owners| owners.borrow().contains(&owner_id))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ResourceKind {
    Index,
    Results,
    Catalog,
}

struct Registry {
    owners: HashMap<u64, Arc<Owner>>,
    resources: HashMap<u64, Arc<RegisteredResource>>,
}

impl Default for Registry {
    fn default() -> Self {
        Self {
            owners: HashMap::new(),
            resources: HashMap::new(),
        }
    }
}

struct Owner {
    lifecycle: Mutex<OwnerLifecycle>,
    idle: Condvar,
    resources: Mutex<HashSet<u64>>,
}

struct OwnerLifecycle {
    accepting: bool,
    in_flight: usize,
}

struct OwnerOperation {
    owner: Arc<Owner>,
}

impl Owner {
    fn new() -> Self {
        Self {
            lifecycle: Mutex::new(OwnerLifecycle {
                accepting: true,
                in_flight: 0,
            }),
            idle: Condvar::new(),
            resources: Mutex::new(HashSet::new()),
        }
    }

    fn enter(self: &Arc<Self>) -> Option<OwnerOperation> {
        let mut lifecycle = self
            .lifecycle
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if !lifecycle.accepting {
            return None;
        }
        lifecycle.in_flight += 1;
        Some(OwnerOperation {
            owner: Arc::clone(self),
        })
    }

    fn stop_accepting(&self) {
        self.lifecycle
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .accepting = false;
    }

    fn wait_until_idle(&self) {
        let mut lifecycle = self
            .lifecycle
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        while lifecycle.in_flight != 0 {
            lifecycle = self
                .idle
                .wait(lifecycle)
                .unwrap_or_else(|poisoned| poisoned.into_inner());
        }
    }
}

impl Drop for OwnerOperation {
    fn drop(&mut self) {
        let mut lifecycle = self
            .owner
            .lifecycle
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        lifecycle.in_flight -= 1;
        if lifecycle.in_flight == 0 {
            self.owner.idle.notify_all();
        }
    }
}

struct RegisteredResource {
    owner_id: u64,
    kind: ResourceKind,
    owner: Option<Arc<Owner>>,
    value: ResourceValue,
}

enum ResourceValue {
    Index(RwLock<SearchIndex>),
    Results(SearchResults),
    Catalog(Mutex<Catalog>),
}

struct ResourceLease {
    resource: Arc<RegisteredResource>,
    _operation: Option<OwnerOperation>,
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

type CopyIntoBuffer = unsafe extern "C" fn(*mut u8, usize) -> i32;
type CopyOutBytes = unsafe extern "C" fn(*const u8, usize) -> i32;
type ReturnHandle = unsafe extern "C" fn(u64) -> i32;

fn guarded<T>(fallback: T, operation: impl FnOnce() -> T) -> T {
    catch_unwind(AssertUnwindSafe(operation)).unwrap_or(fallback)
}

fn registry() -> &'static Mutex<Registry> {
    REGISTRY.get_or_init(|| Mutex::new(Registry::default()))
}

fn next_id(counter: &AtomicU64) -> Option<u64> {
    counter
        .try_update(Ordering::Relaxed, Ordering::Relaxed, |value| {
            value.checked_add(1)
        })
        .ok()
}

fn create_resource(
    owner: Option<Arc<Owner>>,
    owner_id: u64,
    kind: ResourceKind,
    value: ResourceValue,
) -> Option<u64> {
    let handle = next_id(&NEXT_RESOURCE_ID)?;
    let resource = Arc::new(RegisteredResource {
        owner_id,
        kind,
        owner: owner.clone(),
        value,
    });

    if let Some(owner) = owner {
        owner
            .resources
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .insert(handle);
    }
    registry()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .resources
        .insert(handle, resource);
    Some(handle)
}

fn acquire_resource(handle: u64, kind: ResourceKind) -> Option<ResourceLease> {
    let registry = registry()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let resource = registry.resources.get(&handle)?.clone();
    if resource.kind != kind {
        return None;
    }
    let operation = match &resource.owner {
        Some(owner) => Some(owner.enter()?),
        None => None,
    };
    Some(ResourceLease {
        resource,
        _operation: operation,
    })
}

fn unregister_resource(handle: u64, kind: ResourceKind) -> Result<Arc<RegisteredResource>, i32> {
    let lease = acquire_resource(handle, kind).ok_or(INVALID_ARGUMENT)?;
    let resource = {
        let mut registry = registry()
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let Some(current) = registry.resources.get(&handle) else {
            return Err(INVALID_ARGUMENT);
        };
        if !Arc::ptr_eq(current, &lease.resource) {
            return Err(INVALID_ARGUMENT);
        }
        registry.resources.remove(&handle).ok_or(INVALID_ARGUMENT)?
    };

    if let Some(owner) = &resource.owner {
        owner
            .resources
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .remove(&handle);
    }
    drop(lease);
    Ok(resource)
}

fn create_index_for_owner(owner_id: u64) -> u64 {
    let owner = {
        let registry = registry()
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        registry.owners.get(&owner_id).cloned()
    };
    let Some(owner) = owner else {
        return 0;
    };
    let Some(_operation) = owner.enter() else {
        return 0;
    };
    create_resource(
        Some(owner),
        owner_id,
        ResourceKind::Index,
        ResourceValue::Index(RwLock::new(SearchIndex::default())),
    )
    .unwrap_or(0)
}

fn copy_input(len: usize, owner_id: u64, callback: Option<CopyIntoBuffer>) -> Result<Vec<u8>, i32> {
    let Some(callback) = callback else {
        return Err(INVALID_ARGUMENT);
    };
    let mut bytes = vec![0; len];
    let _callback_scope = CallbackScope::enter(owner_id);
    if unsafe { callback(bytes.as_mut_ptr(), len) } != OK {
        return Err(CALLBACK_FAILED);
    }
    Ok(bytes)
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

fn take_i64(bytes: &[u8], offset: &mut usize) -> Result<i64, i32> {
    let end = offset.checked_add(8).ok_or(MALFORMED_INPUT)?;
    let field = bytes.get(*offset..end).ok_or(MALFORMED_INPUT)?;
    *offset = end;
    Ok(i64::from_le_bytes(
        field.try_into().map_err(|_| MALFORMED_INPUT)?,
    ))
}

fn take_optional_string(bytes: &[u8], offset: &mut usize) -> Result<Option<String>, i32> {
    match bytes.get(*offset).copied() {
        Some(0) => {
            *offset += 1;
            Ok(None)
        }
        Some(1) => {
            *offset += 1;
            take_string(bytes, offset).map(Some)
        }
        _ => Err(MALFORMED_INPUT),
    }
}

fn take_optional_i64(bytes: &[u8], offset: &mut usize) -> Result<Option<i64>, i32> {
    match bytes.get(*offset).copied() {
        Some(0) => {
            *offset += 1;
            Ok(None)
        }
        Some(1) => {
            *offset += 1;
            take_i64(bytes, offset).map(Some)
        }
        _ => Err(MALFORMED_INPUT),
    }
}

fn take_source_id(bytes: &[u8], offset: &mut usize) -> Result<SourceId, i32> {
    let kind = SourceKind::try_from(
        u32::try_from(take_u32(bytes, offset)?).map_err(|_| INVALID_ARGUMENT)?,
    )
    .map_err(|_| CATALOG_INVALID_SOURCE)?;
    let value = take_string(bytes, offset)?;
    Ok(SourceId::new(kind, value))
}

fn parse_catalog_track(bytes: &[u8]) -> Result<NewTrack, i32> {
    let mut offset = 0;
    let primary = take_source_id(bytes, &mut offset)?;
    let alias_count = take_u32(bytes, &mut offset)?;
    if alias_count > MAX_RECORDS {
        return Err(INVALID_ARGUMENT);
    }
    let mut aliases = Vec::with_capacity(alias_count);
    for _ in 0..alias_count {
        aliases.push(take_source_id(bytes, &mut offset)?);
    }
    let metadata = TrackMetadata {
        title: take_string(bytes, &mut offset)?,
        artist: take_string(bytes, &mut offset)?,
        album: take_string(bytes, &mut offset)?,
        file_ref: take_string(bytes, &mut offset)?,
        duration_ms: take_i64(bytes, &mut offset)?,
        track_number: take_i64(bytes, &mut offset)?,
        artwork_ref: take_optional_string(bytes, &mut offset)?,
        date_added_ms: take_optional_i64(bytes, &mut offset)?,
    };
    if offset != bytes.len() {
        return Err(MALFORMED_INPUT);
    }
    Ok(NewTrack {
        source: TrackSource::new(primary, aliases),
        metadata,
    })
}

fn parse_catalog_tracks(bytes: &[u8]) -> Result<Vec<NewTrack>, i32> {
    let mut offset = 0;
    let count = take_u32(bytes, &mut offset)?;
    if count > MAX_RECORDS {
        return Err(INVALID_ARGUMENT);
    }
    let mut tracks = Vec::with_capacity(count);
    for _ in 0..count {
        let len = take_u32(bytes, &mut offset)?;
        let end = offset.checked_add(len).ok_or(MALFORMED_INPUT)?;
        let record = bytes.get(offset..end).ok_or(MALFORMED_INPUT)?;
        tracks.push(parse_catalog_track(record)?);
        offset = end;
    }
    if offset != bytes.len() {
        return Err(MALFORMED_INPUT);
    }
    Ok(tracks)
}

fn push_string(bytes: &mut Vec<u8>, value: &str) -> Result<(), i32> {
    let len = u32::try_from(value.len()).map_err(|_| INVALID_ARGUMENT)?;
    bytes.extend_from_slice(&len.to_le_bytes());
    bytes.extend_from_slice(value.as_bytes());
    Ok(())
}

fn push_source_id(bytes: &mut Vec<u8>, source_id: &SourceId) -> Result<(), i32> {
    bytes.extend_from_slice(&(source_id.kind as u32).to_le_bytes());
    push_string(bytes, &source_id.value)
}

fn push_optional_string(bytes: &mut Vec<u8>, value: Option<&str>) -> Result<(), i32> {
    match value {
        Some(value) => {
            bytes.push(1);
            push_string(bytes, value)
        }
        None => {
            bytes.push(0);
            Ok(())
        }
    }
}

fn push_optional_i64(bytes: &mut Vec<u8>, value: Option<i64>) {
    match value {
        Some(value) => {
            bytes.push(1);
            bytes.extend_from_slice(&value.to_le_bytes());
        }
        None => bytes.push(0),
    }
}

fn encode_catalog_track(track: &Track) -> Result<Vec<u8>, i32> {
    let mut bytes = Vec::new();
    bytes.extend_from_slice(&track.id.0.to_le_bytes());
    push_source_id(&mut bytes, &track.source.primary)?;
    let alias_count = u32::try_from(track.source.aliases.len()).map_err(|_| INVALID_ARGUMENT)?;
    bytes.extend_from_slice(&alias_count.to_le_bytes());
    for alias in &track.source.aliases {
        push_source_id(&mut bytes, alias)?;
    }
    push_string(&mut bytes, &track.metadata.title)?;
    push_string(&mut bytes, &track.metadata.artist)?;
    push_string(&mut bytes, &track.metadata.album)?;
    push_string(&mut bytes, &track.metadata.file_ref)?;
    bytes.extend_from_slice(&track.metadata.duration_ms.to_le_bytes());
    bytes.extend_from_slice(&track.metadata.track_number.to_le_bytes());
    push_optional_string(&mut bytes, track.metadata.artwork_ref.as_deref())?;
    push_optional_i64(&mut bytes, track.metadata.date_added_ms);
    if bytes.len() > MAX_CATALOG_BYTES {
        return Err(INVALID_ARGUMENT);
    }
    Ok(bytes)
}

fn copy_output(bytes: &[u8], owner_id: u64, callback: Option<CopyOutBytes>) -> Result<(), i32> {
    let Some(callback) = callback else {
        return Err(INVALID_ARGUMENT);
    };
    let pointer = if bytes.is_empty() {
        std::ptr::null()
    } else {
        bytes.as_ptr()
    };
    let _callback_scope = CallbackScope::enter(owner_id);
    if unsafe { callback(pointer, bytes.len()) } != OK {
        return Err(CALLBACK_FAILED);
    }
    Ok(())
}

fn catalog_status(error: CatalogError) -> i32 {
    match error {
        CatalogError::InvalidSource => CATALOG_INVALID_SOURCE,
        CatalogError::AlreadyExists => CATALOG_ALREADY_EXISTS,
        CatalogError::NotFound => CATALOG_NOT_FOUND,
        CatalogError::DuplicateSource => CATALOG_DUPLICATE_SOURCE,
        CatalogError::IdExhausted => PANIC,
        CatalogError::StaleRevision => CATALOG_STALE_REVISION,
    }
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
pub extern "C" fn airpulse_search_index_create() -> u64 {
    guarded(0, || {
        create_resource(
            None,
            0,
            ResourceKind::Index,
            ResourceValue::Index(RwLock::new(SearchIndex::default())),
        )
        .unwrap_or(0)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_owner_create() -> u64 {
    guarded(0, || {
        let Some(owner_id) = next_id(&NEXT_OWNER_ID) else {
            return 0;
        };
        registry()
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .owners
            .insert(owner_id, Arc::new(Owner::new()));
        owner_id
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_index_create_for_owner(owner_id: u64) -> u64 {
    guarded(0, || create_index_for_owner(owner_id))
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_owner_destroy(owner_id: u64) -> i32 {
    guarded(PANIC, || {
        if callback_is_active_for(owner_id) {
            return INVALID_ARGUMENT;
        }
        let owner = {
            let mut registry = registry()
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            let Some(owner) = registry.owners.get(&owner_id).cloned() else {
                return INVALID_ARGUMENT;
            };
            owner.stop_accepting();
            registry.owners.remove(&owner_id);
            owner
        };
        owner.wait_until_idle();
        let handles = owner
            .resources
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .drain()
            .collect::<Vec<_>>();
        let resources = {
            let mut registry = registry()
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            handles
                .into_iter()
                .filter_map(|handle| registry.resources.remove(&handle))
                .collect::<Vec<_>>()
        };
        drop(resources);
        OK
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_index_destroy(index: u64) -> i32 {
    guarded(PANIC, || {
        match unregister_resource(index, ResourceKind::Index) {
            Ok(resource) => {
                drop(resource);
                OK
            }
            Err(error) => error,
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_index_replace(
    index: u64,
    data_len: usize,
    copy_data: Option<CopyIntoBuffer>,
) -> i32 {
    guarded(PANIC, || {
        let Some(lease) = acquire_resource(index, ResourceKind::Index) else {
            return INVALID_ARGUMENT;
        };
        if data_len > MAX_INDEX_BYTES {
            return INVALID_ARGUMENT;
        }
        let bytes = match copy_input(data_len, lease.resource.owner_id, copy_data) {
            Ok(bytes) => bytes,
            Err(error) => return error,
        };
        let records = match parse_records(&bytes) {
            Ok(records) => records,
            Err(error) => return error,
        };
        let ResourceValue::Index(index) = &lease.resource.value else {
            return INVALID_ARGUMENT;
        };
        index
            .write()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .records = records;
        OK
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_index_search(
    index: u64,
    query_len: usize,
    copy_query: Option<CopyIntoBuffer>,
    return_results: Option<ReturnHandle>,
) -> i32 {
    guarded(PANIC, || {
        let Some(lease) = acquire_resource(index, ResourceKind::Index) else {
            return INVALID_ARGUMENT;
        };
        if query_len > MAX_QUERY_BYTES {
            return INVALID_ARGUMENT;
        }
        let query_bytes = match copy_input(query_len, lease.resource.owner_id, copy_query) {
            Ok(bytes) => bytes,
            Err(error) => return error,
        };
        let query = match str::from_utf8(&query_bytes) {
            Ok(query) => query.to_lowercase(),
            Err(_) => return INVALID_UTF8,
        };
        let ResourceValue::Index(index) = &lease.resource.value else {
            return INVALID_ARGUMENT;
        };
        let ids = index
            .read()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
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
        let Some(return_results) = return_results else {
            return INVALID_ARGUMENT;
        };
        let Some(handle) = next_id(&NEXT_RESOURCE_ID) else {
            return PANIC;
        };
        let owner_id = lease.resource.owner_id;
        let _callback_scope = CallbackScope::enter(owner_id);
        if unsafe { return_results(handle) } != OK {
            return CALLBACK_FAILED;
        }
        let owner = lease.resource.owner.clone();
        let resource = Arc::new(RegisteredResource {
            owner_id,
            kind: ResourceKind::Results,
            owner: owner.clone(),
            value: ResourceValue::Results(SearchResults { ids }),
        });
        if let Some(owner) = owner {
            owner
                .resources
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .insert(handle);
        }
        registry()
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .resources
            .insert(handle, resource);
        OK
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_results_count(results: u64) -> usize {
    guarded(0, || {
        let Some(lease) = acquire_resource(results, ResourceKind::Results) else {
            return 0;
        };
        let ResourceValue::Results(results) = &lease.resource.value else {
            return 0;
        };
        results.ids.len()
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_results_id_copy(
    results: u64,
    position: usize,
    copy_id: Option<CopyOutBytes>,
) -> i32 {
    guarded(PANIC, || {
        let Some(lease) = acquire_resource(results, ResourceKind::Results) else {
            return INVALID_ARGUMENT;
        };
        let ResourceValue::Results(results) = &lease.resource.value else {
            return INVALID_ARGUMENT;
        };
        let Some(id) = results.ids.get(position) else {
            return INVALID_ARGUMENT;
        };
        let Some(copy_id) = copy_id else {
            return INVALID_ARGUMENT;
        };
        let pointer = if id.is_empty() {
            std::ptr::null()
        } else {
            id.as_ptr()
        };
        let _callback_scope = CallbackScope::enter(lease.resource.owner_id);
        if unsafe { copy_id(pointer, id.len()) } != OK {
            return CALLBACK_FAILED;
        }
        OK
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_search_results_destroy(results: u64) -> i32 {
    guarded(PANIC, || {
        match unregister_resource(results, ResourceKind::Results) {
            Ok(resource) => {
                drop(resource);
                OK
            }
            Err(error) => error,
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_catalog_v1_create_for_owner(owner_id: u64) -> u64 {
    guarded(0, || {
        let owner = {
            let registry = registry()
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            registry.owners.get(&owner_id).cloned()
        };
        let Some(owner) = owner else {
            return 0;
        };
        let Some(_operation) = owner.enter() else {
            return 0;
        };
        create_resource(
            Some(owner),
            owner_id,
            ResourceKind::Catalog,
            ResourceValue::Catalog(Mutex::new(Catalog::default())),
        )
        .unwrap_or(0)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_catalog_v1_destroy(catalog: u64) -> i32 {
    guarded(PANIC, || {
        match unregister_resource(catalog, ResourceKind::Catalog) {
            Ok(resource) => {
                drop(resource);
                OK
            }
            Err(error) => error,
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_catalog_v1_insert_track(
    catalog: u64,
    data_len: usize,
    copy_data: Option<CopyIntoBuffer>,
    copy_track_id: Option<CopyOutBytes>,
) -> i32 {
    guarded(PANIC, || {
        if copy_track_id.is_none() || data_len > MAX_CATALOG_BYTES {
            return INVALID_ARGUMENT;
        }
        let Some(lease) = acquire_resource(catalog, ResourceKind::Catalog) else {
            return INVALID_ARGUMENT;
        };
        let bytes = match copy_input(data_len, lease.resource.owner_id, copy_data) {
            Ok(bytes) => bytes,
            Err(error) => return error,
        };
        let new_track = match parse_catalog_track(&bytes) {
            Ok(track) => track,
            Err(error) => return error,
        };
        let ResourceValue::Catalog(catalog) = &lease.resource.value else {
            return INVALID_ARGUMENT;
        };
        let mut catalog = catalog
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let id = match catalog.insert_track(new_track) {
            Ok(id) => id,
            Err(error) => return catalog_status(error),
        };
        match copy_output(&id.0.to_le_bytes(), lease.resource.owner_id, copy_track_id) {
            Ok(()) => OK,
            Err(error) => {
                let _ = catalog.remove_track(id);
                error
            }
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_catalog_v1_update_track(
    catalog: u64,
    track_id: u64,
    data_len: usize,
    copy_data: Option<CopyIntoBuffer>,
) -> i32 {
    guarded(PANIC, || {
        if data_len > MAX_CATALOG_BYTES {
            return INVALID_ARGUMENT;
        }
        let Some(lease) = acquire_resource(catalog, ResourceKind::Catalog) else {
            return INVALID_ARGUMENT;
        };
        let bytes = match copy_input(data_len, lease.resource.owner_id, copy_data) {
            Ok(bytes) => bytes,
            Err(error) => return error,
        };
        let new_track = match parse_catalog_track(&bytes) {
            Ok(track) => track,
            Err(error) => return error,
        };
        let ResourceValue::Catalog(catalog) = &lease.resource.value else {
            return INVALID_ARGUMENT;
        };
        match catalog
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .update_track(TrackId(track_id), new_track)
        {
            Ok(()) => OK,
            Err(error) => catalog_status(error),
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_catalog_v1_remove_track(catalog: u64, track_id: u64) -> i32 {
    guarded(PANIC, || {
        let Some(lease) = acquire_resource(catalog, ResourceKind::Catalog) else {
            return INVALID_ARGUMENT;
        };
        let ResourceValue::Catalog(catalog) = &lease.resource.value else {
            return INVALID_ARGUMENT;
        };
        match catalog
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .remove_track(TrackId(track_id))
        {
            Ok(_) => OK,
            Err(error) => catalog_status(error),
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_catalog_v1_get_track(
    catalog: u64,
    track_id: u64,
    copy_track: Option<CopyOutBytes>,
) -> i32 {
    guarded(PANIC, || {
        let Some(lease) = acquire_resource(catalog, ResourceKind::Catalog) else {
            return INVALID_ARGUMENT;
        };
        let ResourceValue::Catalog(catalog) = &lease.resource.value else {
            return INVALID_ARGUMENT;
        };
        let track = match catalog
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .get_track(TrackId(track_id))
        {
            Some(track) => track,
            None => return CATALOG_NOT_FOUND,
        };
        let bytes = match encode_catalog_track(&track) {
            Ok(bytes) => bytes,
            Err(error) => return error,
        };
        match copy_output(&bytes, lease.resource.owner_id, copy_track) {
            Ok(()) => OK,
            Err(error) => error,
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_catalog_v1_get_all_tracks(
    catalog: u64,
    copy_tracks: Option<CopyOutBytes>,
) -> i32 {
    guarded(PANIC, || {
        let Some(lease) = acquire_resource(catalog, ResourceKind::Catalog) else {
            return INVALID_ARGUMENT;
        };
        let ResourceValue::Catalog(catalog) = &lease.resource.value else {
            return INVALID_ARGUMENT;
        };
        let tracks = catalog
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .get_all_tracks();
        let count = match u32::try_from(tracks.len()) {
            Ok(count) => count,
            Err(_) => return INVALID_ARGUMENT,
        };
        let mut bytes = Vec::new();
        bytes.extend_from_slice(&count.to_le_bytes());
        for track in tracks {
            let encoded = match encode_catalog_track(&track) {
                Ok(encoded) => encoded,
                Err(error) => return error,
            };
            let len = match u32::try_from(encoded.len()) {
                Ok(len) => len,
                Err(_) => return INVALID_ARGUMENT,
            };
            bytes.extend_from_slice(&len.to_le_bytes());
            bytes.extend_from_slice(&encoded);
            if bytes.len() > MAX_CATALOG_BYTES {
                return INVALID_ARGUMENT;
            }
        }
        match copy_output(&bytes, lease.resource.owner_id, copy_tracks) {
            Ok(()) => OK,
            Err(error) => error,
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_catalog_v1_get_track_count(
    catalog: u64,
    copy_count: Option<CopyOutBytes>,
) -> i32 {
    guarded(PANIC, || {
        if copy_count.is_none() {
            return INVALID_ARGUMENT;
        }
        let Some(lease) = acquire_resource(catalog, ResourceKind::Catalog) else {
            return INVALID_ARGUMENT;
        };
        let ResourceValue::Catalog(catalog) = &lease.resource.value else {
            return INVALID_ARGUMENT;
        };
        let count = catalog
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .get_track_count();
        let Ok(count) = u64::try_from(count) else {
            return PANIC;
        };
        match copy_output(&count.to_le_bytes(), lease.resource.owner_id, copy_count) {
            Ok(()) => OK,
            Err(error) => error,
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_catalog_v1_clear_catalog(catalog: u64) -> i32 {
    guarded(PANIC, || {
        let Some(lease) = acquire_resource(catalog, ResourceKind::Catalog) else {
            return INVALID_ARGUMENT;
        };
        let ResourceValue::Catalog(catalog) = &lease.resource.value else {
            return INVALID_ARGUMENT;
        };
        catalog
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clear_catalog();
        OK
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_catalog_v1_resolve_source_id(
    catalog: u64,
    source_kind: u32,
    source_id_len: usize,
    copy_source_id: Option<CopyIntoBuffer>,
    copy_track_id: Option<CopyOutBytes>,
) -> i32 {
    guarded(PANIC, || {
        if copy_track_id.is_none() || source_id_len > MAX_CATALOG_BYTES {
            return INVALID_ARGUMENT;
        }
        let kind = match SourceKind::try_from(source_kind) {
            Ok(kind) => kind,
            Err(()) => return CATALOG_INVALID_SOURCE,
        };
        let Some(lease) = acquire_resource(catalog, ResourceKind::Catalog) else {
            return INVALID_ARGUMENT;
        };
        let bytes = match copy_input(source_id_len, lease.resource.owner_id, copy_source_id) {
            Ok(bytes) => bytes,
            Err(error) => return error,
        };
        let value = match str::from_utf8(&bytes) {
            Ok(value) => value,
            Err(_) => return INVALID_UTF8,
        };
        if value.is_empty() {
            return CATALOG_INVALID_SOURCE;
        }
        let source_id = SourceId::new(kind, value);
        let ResourceValue::Catalog(catalog) = &lease.resource.value else {
            return INVALID_ARGUMENT;
        };
        let resolution = catalog
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .resolve_source_id(&source_id);
        let id = match resolution {
            catalog::IdentityResolution::Resolved(id) => id,
            catalog::IdentityResolution::Ambiguous(_) => return CATALOG_AMBIGUOUS_SOURCE,
            catalog::IdentityResolution::NotFound => return CATALOG_NOT_FOUND,
        };
        match copy_output(&id.0.to_le_bytes(), lease.resource.owner_id, copy_track_id) {
            Ok(()) => OK,
            Err(error) => error,
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_catalog_v1_synchronize(
    catalog: u64,
    data_len: usize,
    copy_data: Option<CopyIntoBuffer>,
    copy_result: Option<CopyOutBytes>,
) -> i32 {
    guarded(PANIC, || {
        if copy_result.is_none() || data_len > MAX_CATALOG_BYTES {
            return INVALID_ARGUMENT;
        }
        let Some(lease) = acquire_resource(catalog, ResourceKind::Catalog) else {
            return INVALID_ARGUMENT;
        };
        let bytes = match copy_input(data_len, lease.resource.owner_id, copy_data) {
            Ok(bytes) => bytes,
            Err(error) => return error,
        };
        let tracks = match parse_catalog_tracks(&bytes) {
            Ok(tracks) => tracks,
            Err(error) => return error,
        };
        let ResourceValue::Catalog(catalog) = &lease.resource.value else {
            return INVALID_ARGUMENT;
        };
        let result = match catalog
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .synchronize(tracks)
        {
            Ok(result) => result,
            Err(error) => return catalog_status(error),
        };
        let (Ok(inserted), Ok(updated), Ok(removed)) = (
            u64::try_from(result.inserted),
            u64::try_from(result.updated),
            u64::try_from(result.removed),
        ) else {
            return PANIC;
        };
        let mut bytes = Vec::with_capacity(24);
        bytes.extend_from_slice(&inserted.to_le_bytes());
        bytes.extend_from_slice(&updated.to_le_bytes());
        bytes.extend_from_slice(&removed.to_le_bytes());
        match copy_output(&bytes, lease.resource.owner_id, copy_result) {
            Ok(()) => OK,
            Err(CALLBACK_FAILED) => CATALOG_SYNC_RESULT_DELIVERY_FAILED,
            Err(error) => error,
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn airpulse_catalog_v2_synchronize(
    catalog: u64,
    revision: u64,
    data_len: usize,
    copy_data: Option<CopyIntoBuffer>,
    copy_result: Option<CopyOutBytes>,
) -> i32 {
    guarded(PANIC, || {
        if revision == 0 || copy_result.is_none() || data_len > MAX_CATALOG_BYTES {
            return INVALID_ARGUMENT;
        }
        let Some(lease) = acquire_resource(catalog, ResourceKind::Catalog) else {
            return INVALID_ARGUMENT;
        };
        let bytes = match copy_input(data_len, lease.resource.owner_id, copy_data) {
            Ok(bytes) => bytes,
            Err(error) => return error,
        };
        let tracks = match parse_catalog_tracks(&bytes) {
            Ok(tracks) => tracks,
            Err(error) => return error,
        };
        let ResourceValue::Catalog(catalog) = &lease.resource.value else {
            return INVALID_ARGUMENT;
        };
        let result = match catalog
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .synchronize_at_revision(revision, tracks)
        {
            Ok(result) => result,
            Err(error) => return catalog_status(error),
        };
        let (Ok(inserted), Ok(updated), Ok(removed)) = (
            u64::try_from(result.inserted),
            u64::try_from(result.updated),
            u64::try_from(result.removed),
        ) else {
            return PANIC;
        };
        let mut output = [0u8; 32];
        output[..8].copy_from_slice(&revision.to_le_bytes());
        output[8..16].copy_from_slice(&inserted.to_le_bytes());
        output[16..24].copy_from_slice(&updated.to_le_bytes());
        output[24..32].copy_from_slice(&removed.to_le_bytes());
        match catch_unwind(AssertUnwindSafe(|| {
            copy_output(&output, lease.resource.owner_id, copy_result)
        })) {
            Ok(Ok(())) => OK,
            Ok(Err(_)) | Err(_) => CATALOG_SYNC_RESULT_DELIVERY_FAILED,
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::{Cell, RefCell};
    use std::sync::{Barrier, mpsc};
    use std::thread;

    thread_local! {
        static TEST_INPUT: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
        static TEST_OUTPUT: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
        static TEST_HANDLE: Cell<u64> = const { Cell::new(0) };
        static TEST_REENTRANT_OWNER: Cell<u64> = const { Cell::new(0) };
        static TEST_REENTRANT_DESTROY_STATUS: Cell<i32> = const { Cell::new(PANIC) };
        static TEST_BLOCK: RefCell<Option<(Arc<Barrier>, Arc<Barrier>)>> = const { RefCell::new(None) };
    }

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

    fn encode_catalog_track(kind: u32, source_id: &str, title: &str, file_ref: &str) -> Vec<u8> {
        let mut bytes = Vec::new();
        bytes.extend_from_slice(&kind.to_le_bytes());
        for value in [source_id] {
            bytes.extend_from_slice(&(value.len() as u32).to_le_bytes());
            bytes.extend_from_slice(value.as_bytes());
        }
        bytes.extend_from_slice(&0u32.to_le_bytes());
        for value in [title, "artist", "album", file_ref] {
            bytes.extend_from_slice(&(value.len() as u32).to_le_bytes());
            bytes.extend_from_slice(value.as_bytes());
        }
        bytes.extend_from_slice(&1234i64.to_le_bytes());
        bytes.extend_from_slice(&7i64.to_le_bytes());
        bytes.push(0);
        bytes.push(0);
        bytes
    }

    fn encode_catalog_track_with_alias(
        kind: u32,
        source_id: &str,
        alias_kind: u32,
        alias_id: &str,
        title: &str,
        file_ref: &str,
    ) -> Vec<u8> {
        let mut bytes = Vec::new();
        bytes.extend_from_slice(&kind.to_le_bytes());
        bytes.extend_from_slice(&(source_id.len() as u32).to_le_bytes());
        bytes.extend_from_slice(source_id.as_bytes());
        bytes.extend_from_slice(&1u32.to_le_bytes());
        bytes.extend_from_slice(&alias_kind.to_le_bytes());
        bytes.extend_from_slice(&(alias_id.len() as u32).to_le_bytes());
        bytes.extend_from_slice(alias_id.as_bytes());
        for value in [title, "artist", "album", file_ref] {
            bytes.extend_from_slice(&(value.len() as u32).to_le_bytes());
            bytes.extend_from_slice(value.as_bytes());
        }
        bytes.extend_from_slice(&1234i64.to_le_bytes());
        bytes.extend_from_slice(&7i64.to_le_bytes());
        bytes.push(0);
        bytes.push(0);
        bytes
    }

    fn encode_catalog_snapshot(records: &[Vec<u8>]) -> Vec<u8> {
        let mut bytes = Vec::new();
        bytes.extend_from_slice(&(records.len() as u32).to_le_bytes());
        for record in records {
            bytes.extend_from_slice(&(record.len() as u32).to_le_bytes());
            bytes.extend_from_slice(record);
        }
        bytes
    }

    unsafe extern "C" fn copy_test_input(destination: *mut u8, len: usize) -> i32 {
        TEST_BLOCK.with(|block| {
            if let Some((entered, release)) = block.borrow_mut().take() {
                entered.wait();
                release.wait();
            }
        });
        TEST_INPUT.with(|input| {
            let input = input.borrow();
            if input.len() != len {
                return CALLBACK_FAILED;
            }
            if len > 0 {
                unsafe { std::ptr::copy_nonoverlapping(input.as_ptr(), destination, len) };
            }
            OK
        })
    }

    unsafe extern "C" fn copy_test_output(source: *const u8, len: usize) -> i32 {
        TEST_OUTPUT.with(|output| {
            let mut output = output.borrow_mut();
            output.clear();
            if len > 0 {
                output.extend_from_slice(unsafe { std::slice::from_raw_parts(source, len) });
            }
        });
        OK
    }

    unsafe extern "C" fn fail_test_output(_source: *const u8, _len: usize) -> i32 {
        CALLBACK_FAILED
    }

    unsafe extern "C" fn store_test_handle(handle: u64) -> i32 {
        TEST_HANDLE.with(|stored| stored.set(handle));
        OK
    }

    unsafe extern "C" fn destroy_owner_and_store_test_handle(handle: u64) -> i32 {
        let owner_id = TEST_REENTRANT_OWNER.with(Cell::get);
        let status = airpulse_search_owner_destroy(owner_id);
        TEST_REENTRANT_DESTROY_STATUS.with(|stored| stored.set(status));
        unsafe { store_test_handle(handle) }
    }

    fn set_input(input: Vec<u8>) {
        TEST_INPUT.with(|value| *value.borrow_mut() = input);
    }

    fn set_callback_block(entered: Arc<Barrier>, release: Arc<Barrier>) {
        TEST_BLOCK.with(|block| *block.borrow_mut() = Some((entered, release)));
    }

    fn get_owner(owner_id: u64) -> Arc<Owner> {
        registry()
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .owners
            .get(&owner_id)
            .unwrap()
            .clone()
    }

    fn wait_until_owner_stops_accepting(owner: &Owner) {
        while owner
            .lifecycle
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .accepting
        {
            thread::yield_now();
        }
    }

    fn create_populated_index(owner_id: u64) -> u64 {
        let index = airpulse_search_index_create_for_owner(owner_id);
        assert_ne!(index, 0);
        set_input(encode(&[("song-1", "Blue Sky", "North", "Morning")]));
        assert_eq!(
            airpulse_search_index_replace(
                index,
                TEST_INPUT.with(|bytes| bytes.borrow().len()),
                Some(copy_test_input)
            ),
            OK
        );
        index
    }

    fn synchronize_v2(catalog: u64, revision: u64, snapshot: Vec<u8>) -> i32 {
        set_input(snapshot.clone());
        airpulse_catalog_v2_synchronize(
            catalog,
            revision,
            snapshot.len(),
            Some(copy_test_input),
            Some(copy_test_output),
        )
    }

    fn search(index: u64, query: &[u8]) -> Result<(u64, Vec<String>), i32> {
        set_input(query.to_vec());
        TEST_HANDLE.with(|handle| handle.set(0));
        let status = airpulse_search_index_search(
            index,
            query.len(),
            Some(copy_test_input),
            Some(store_test_handle),
        );
        if status != OK {
            return Err(status);
        }
        let results = TEST_HANDLE.with(Cell::get);
        let count = airpulse_search_results_count(results);
        let mut ids = Vec::with_capacity(count);
        for position in 0..count {
            let status = airpulse_search_results_id_copy(results, position, Some(copy_test_output));
            if status != OK {
                return Err(status);
            }
            let id = TEST_OUTPUT.with(|bytes| {
                String::from_utf8(bytes.borrow().clone()).expect("Rust IDs are valid UTF-8")
            });
            ids.push(id);
        }
        Ok((results, ids))
    }

    #[test]
    fn matches_title_artist_and_album() {
        let records = [
            ("1", "Blue Sky", "North", "Morning"),
            ("2", "Quiet", "Blue North", "Night"),
            ("3", "Other", "South", "Blue Sky"),
        ];
        let owner = airpulse_search_owner_create();
        let index = airpulse_search_index_create_for_owner(owner);
        set_input(encode(&records));
        assert_eq!(
            airpulse_search_index_replace(
                index,
                TEST_INPUT.with(|bytes| bytes.borrow().len()),
                Some(copy_test_input)
            ),
            OK
        );
        assert_eq!(search(index, b"sky").unwrap().1, ["1", "3"]);
        assert_eq!(search(index, b"north").unwrap().1, ["1", "2"]);
        assert_eq!(search(index, b"morning").unwrap().1, ["1"]);
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
    }

    #[test]
    fn no_match_and_empty_query_follow_library_semantics() {
        let records = [
            ("1", "One", "Artist", "Album"),
            ("2", "Two", "Artist", "Album"),
        ];
        let owner = airpulse_search_owner_create();
        let index = airpulse_search_index_create_for_owner(owner);
        set_input(encode(&records));
        assert_eq!(
            airpulse_search_index_replace(
                index,
                TEST_INPUT.with(|bytes| bytes.borrow().len()),
                Some(copy_test_input)
            ),
            OK
        );
        assert!(search(index, b"missing").unwrap().1.is_empty());
        assert_eq!(search(index, b"").unwrap().1, ["1", "2"]);
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
    }

    #[test]
    fn matching_is_case_insensitive_without_accent_folding() {
        let records = [("1", "CAFÉ", "ÄRTIST", "東京")];
        let owner = airpulse_search_owner_create();
        let index = airpulse_search_index_create_for_owner(owner);
        set_input(encode(&records));
        assert_eq!(
            airpulse_search_index_replace(
                index,
                TEST_INPUT.with(|bytes| bytes.borrow().len()),
                Some(copy_test_input)
            ),
            OK
        );
        assert_eq!(search(index, "café".as_bytes()).unwrap().1, ["1"]);
        assert_eq!(search(index, "ärtist".as_bytes()).unwrap().1, ["1"]);
        assert_eq!(search(index, b"cafe").unwrap().1, Vec::<String>::new());
        assert_eq!(search(index, "東京".as_bytes()).unwrap().1, ["1"]);
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
    }

    #[test]
    fn preserves_duplicate_matches_and_library_order() {
        let records = [
            ("later", "Echo", "A", "B"),
            ("first", "Echo", "A", "B"),
            ("later", "Echo", "A", "B"),
        ];
        let owner = airpulse_search_owner_create();
        let index = airpulse_search_index_create_for_owner(owner);
        set_input(encode(&records));
        assert_eq!(
            airpulse_search_index_replace(
                index,
                TEST_INPUT.with(|bytes| bytes.borrow().len()),
                Some(copy_test_input)
            ),
            OK
        );
        assert_eq!(
            search(index, b"echo").unwrap().1,
            ["later", "first", "later"]
        );
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
    }

    #[test]
    fn index_lifecycle_and_ffi_inputs_are_checked() {
        assert_eq!(airpulse_search_index_destroy(0), INVALID_ARGUMENT);
        let index = airpulse_search_index_create();
        assert_ne!(index, 0);
        set_input(vec![1, 0, 0, 0, 9, 0, 0, 0, b'x']);
        assert_eq!(
            airpulse_search_index_replace(index, 9, Some(copy_test_input)),
            MALFORMED_INPUT
        );
        set_input(vec![1, 0, 0, 0, 1, 0, 0, 0, 0xff]);
        assert_eq!(
            airpulse_search_index_replace(index, 9, Some(copy_test_input)),
            INVALID_UTF8
        );
        set_input(vec![0xff]);
        assert_eq!(
            airpulse_search_index_search(index, 1, Some(copy_test_input), Some(store_test_handle),),
            INVALID_UTF8
        );
        assert_eq!(airpulse_search_index_destroy(index), OK);
        assert_eq!(airpulse_search_index_destroy(index), INVALID_ARGUMENT);
    }

    #[test]
    fn destroying_results_then_owner_is_safe() {
        let owner = airpulse_search_owner_create();
        let index = create_populated_index(owner);
        let (results, ids) = search(index, b"blue").unwrap();
        assert_eq!(ids, ["song-1"]);
        assert_eq!(airpulse_search_results_destroy(results), OK);
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
        assert_eq!(airpulse_search_results_destroy(results), INVALID_ARGUMENT);
    }

    #[test]
    fn destroying_index_then_owner_is_safe() {
        let owner = airpulse_search_owner_create();
        let index = create_populated_index(owner);
        assert_eq!(airpulse_search_index_destroy(index), OK);
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
    }

    #[test]
    fn repeated_owner_destroy_is_rejected_without_affecting_other_owners() {
        let first = airpulse_search_owner_create();
        let second = airpulse_search_owner_create();
        let second_index = create_populated_index(second);
        assert_eq!(airpulse_search_owner_destroy(first), OK);
        assert_eq!(airpulse_search_owner_destroy(first), INVALID_ARGUMENT);
        assert_eq!(airpulse_search_index_create_for_owner(first), 0);
        assert_eq!(airpulse_search_index_destroy(second_index), OK);
        assert_eq!(airpulse_search_owner_destroy(second), OK);
    }

    #[test]
    fn destroying_index_after_owner_is_rejected() {
        let owner = airpulse_search_owner_create();
        let index = create_populated_index(owner);
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
        assert_eq!(airpulse_search_index_destroy(index), INVALID_ARGUMENT);
        assert_eq!(airpulse_search_index_create_for_owner(owner), 0);
    }

    #[test]
    fn destroying_results_twice_is_rejected() {
        let owner = airpulse_search_owner_create();
        let index = create_populated_index(owner);
        let (results, _) = search(index, b"blue").unwrap();
        assert_eq!(airpulse_search_results_destroy(results), OK);
        assert_eq!(airpulse_search_results_destroy(results), INVALID_ARGUMENT);
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
    }

    #[test]
    fn concurrent_destruction_only_removes_each_handle_once() {
        let index = airpulse_search_index_create();
        let start = Arc::new(Barrier::new(3));
        let threads = (0..2)
            .map(|_| {
                let start = Arc::clone(&start);
                thread::spawn(move || {
                    start.wait();
                    airpulse_search_index_destroy(index)
                })
            })
            .collect::<Vec<_>>();
        start.wait();
        let statuses = threads
            .into_iter()
            .map(|thread| thread.join().unwrap())
            .collect::<Vec<_>>();
        assert_eq!(statuses.iter().filter(|status| **status == OK).count(), 1);
        assert_eq!(
            statuses
                .iter()
                .filter(|status| **status == INVALID_ARGUMENT)
                .count(),
            1
        );

        let owner = airpulse_search_owner_create();
        let index = create_populated_index(owner);
        let (results, _) = search(index, b"blue").unwrap();
        let start = Arc::new(Barrier::new(3));
        let threads = (0..2)
            .map(|_| {
                let start = Arc::clone(&start);
                thread::spawn(move || {
                    start.wait();
                    airpulse_search_results_destroy(results)
                })
            })
            .collect::<Vec<_>>();
        start.wait();
        let statuses = threads
            .into_iter()
            .map(|thread| thread.join().unwrap())
            .collect::<Vec<_>>();
        assert_eq!(statuses.iter().filter(|status| **status == OK).count(), 1);
        assert_eq!(
            statuses
                .iter()
                .filter(|status| **status == INVALID_ARGUMENT)
                .count(),
            1
        );
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
    }

    #[test]
    fn owner_destroy_waits_for_an_active_search() {
        let owner = airpulse_search_owner_create();
        let owner_state = get_owner(owner);
        let index = create_populated_index(owner);
        let entered = Arc::new(Barrier::new(2));
        let release = Arc::new(Barrier::new(2));
        let search_thread = {
            let entered = Arc::clone(&entered);
            let release = Arc::clone(&release);
            thread::spawn(move || {
                set_input(b"blue".to_vec());
                set_callback_block(entered, release);
                TEST_HANDLE.with(|handle| handle.set(0));
                airpulse_search_index_search(
                    index,
                    4,
                    Some(copy_test_input),
                    Some(store_test_handle),
                )
            })
        };
        entered.wait();
        let (finished, completion) = mpsc::channel();
        let destroy_thread = thread::spawn(move || {
            let status = airpulse_search_owner_destroy(owner);
            finished.send(status).unwrap();
        });
        wait_until_owner_stops_accepting(&owner_state);
        assert!(
            completion
                .recv_timeout(std::time::Duration::from_millis(50))
                .is_err()
        );
        release.wait();
        assert_eq!(search_thread.join().unwrap(), OK);
        assert_eq!(completion.recv().unwrap(), OK);
        destroy_thread.join().unwrap();
    }

    #[test]
    fn owner_destroy_waits_for_an_active_replacement() {
        let owner = airpulse_search_owner_create();
        let owner_state = get_owner(owner);
        let index = create_populated_index(owner);
        let payload = encode(&[("song-2", "New", "Artist", "Album")]);
        let payload_len = payload.len();
        let entered = Arc::new(Barrier::new(2));
        let release = Arc::new(Barrier::new(2));
        let replace_thread = {
            let entered = Arc::clone(&entered);
            let release = Arc::clone(&release);
            thread::spawn(move || {
                set_input(payload);
                set_callback_block(entered, release);
                airpulse_search_index_replace(index, payload_len, Some(copy_test_input))
            })
        };
        entered.wait();
        let (finished, completion) = mpsc::channel();
        let destroy_thread = thread::spawn(move || {
            let status = airpulse_search_owner_destroy(owner);
            finished.send(status).unwrap();
        });
        wait_until_owner_stops_accepting(&owner_state);
        assert!(
            completion
                .recv_timeout(std::time::Duration::from_millis(50))
                .is_err()
        );
        release.wait();
        assert_eq!(replace_thread.join().unwrap(), OK);
        assert_eq!(completion.recv().unwrap(), OK);
        destroy_thread.join().unwrap();
    }

    #[test]
    fn owner_destroy_waits_for_an_active_catalog_synchronization() {
        let owner = airpulse_search_owner_create();
        let owner_state = get_owner(owner);
        let catalog = airpulse_catalog_v1_create_for_owner(owner);
        let snapshot = encode_catalog_snapshot(&[encode_catalog_track(
            3,
            "active-sync",
            "active synchronization",
            "/active-sync.mp3",
        )]);
        let entered = Arc::new(Barrier::new(2));
        let release = Arc::new(Barrier::new(2));
        let synchronize_thread = {
            let entered = Arc::clone(&entered);
            let release = Arc::clone(&release);
            thread::spawn(move || {
                set_input(snapshot.clone());
                set_callback_block(entered, release);
                airpulse_catalog_v2_synchronize(
                    catalog,
                    1,
                    snapshot.len(),
                    Some(copy_test_input),
                    Some(copy_test_output),
                )
            })
        };
        entered.wait();

        let (finished, completion) = mpsc::channel();
        let destroy_thread = thread::spawn(move || {
            let status = airpulse_search_owner_destroy(owner);
            finished.send(status).unwrap();
        });
        wait_until_owner_stops_accepting(&owner_state);
        assert!(matches!(
            completion.try_recv(),
            Err(mpsc::TryRecvError::Empty)
        ));

        release.wait();
        assert_eq!(synchronize_thread.join().unwrap(), OK);
        assert_eq!(completion.recv().unwrap(), OK);
        destroy_thread.join().unwrap();
        assert_eq!(airpulse_search_owner_destroy(owner), INVALID_ARGUMENT);
        assert_eq!(airpulse_catalog_v1_destroy(catalog), INVALID_ARGUMENT);
        assert_eq!(
            airpulse_catalog_v1_get_track_count(catalog, Some(copy_test_output)),
            INVALID_ARGUMENT
        );
    }

    #[test]
    fn reentrant_owner_destroy_from_callback_is_rejected() {
        let owner = airpulse_search_owner_create();
        let index = create_populated_index(owner);
        set_input(b"blue".to_vec());
        TEST_HANDLE.with(|handle| handle.set(0));
        TEST_REENTRANT_OWNER.with(|stored| stored.set(owner));
        TEST_REENTRANT_DESTROY_STATUS.with(|stored| stored.set(PANIC));

        assert_eq!(
            airpulse_search_index_search(
                index,
                4,
                Some(copy_test_input),
                Some(destroy_owner_and_store_test_handle),
            ),
            OK
        );
        assert_eq!(
            TEST_REENTRANT_DESTROY_STATUS.with(Cell::get),
            INVALID_ARGUMENT
        );
        let results = TEST_HANDLE.with(Cell::get);
        assert_ne!(results, 0);
        assert_eq!(airpulse_search_results_destroy(results), OK);
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
    }

    #[test]
    fn owners_are_isolated_and_ids_are_not_reused() {
        let first = airpulse_search_owner_create();
        let first_index = create_populated_index(first);
        assert_eq!(airpulse_search_owner_destroy(first), OK);

        let second = airpulse_search_owner_create();
        assert_ne!(first, second);
        let second_index = create_populated_index(second);
        assert_eq!(search(second_index, b"blue").unwrap().1, ["song-1"]);
        assert_eq!(airpulse_search_index_destroy(first_index), INVALID_ARGUMENT);
        assert_eq!(airpulse_search_owner_destroy(second), OK);
    }

    #[test]
    fn concurrent_resource_registration_is_reclaimed_by_owner_destroy() {
        let owner_id = airpulse_search_owner_create();
        let owner = get_owner(owner_id);
        let operation = owner.enter().unwrap();
        let entered = Arc::new(Barrier::new(2));
        let release = Arc::new(Barrier::new(2));
        let create_thread = {
            let owner = Arc::clone(&owner);
            let entered = Arc::clone(&entered);
            let release = Arc::clone(&release);
            thread::spawn(move || {
                entered.wait();
                release.wait();
                create_resource(
                    Some(owner),
                    owner_id,
                    ResourceKind::Index,
                    ResourceValue::Index(RwLock::new(SearchIndex::default())),
                )
                .unwrap()
            })
        };
        entered.wait();
        let (finished, completion) = mpsc::channel();
        let destroy_thread = thread::spawn(move || {
            let status = airpulse_search_owner_destroy(owner_id);
            finished.send(status).unwrap();
        });
        while owner
            .lifecycle
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .accepting
        {
            thread::yield_now();
        }
        release.wait();
        let handle = create_thread.join().unwrap();
        drop(operation);
        assert_eq!(completion.recv().unwrap(), OK);
        destroy_thread.join().unwrap();
        assert_ne!(handle, 0);
        assert_eq!(airpulse_search_index_destroy(handle), INVALID_ARGUMENT);
        assert!(
            !registry()
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .resources
                .contains_key(&handle)
        );
    }

    #[test]
    fn synchronization_callback_failure_is_distinct_and_snapshot_is_applied() {
        let owner = airpulse_search_owner_create();
        let catalog = airpulse_catalog_v1_create_for_owner(owner);
        let snapshot = encode_catalog_snapshot(&[encode_catalog_track(
            2,
            "/music/callback.mp3",
            "Callback",
            "/music/callback.mp3",
        )]);
        set_input(snapshot.clone());
        assert_eq!(
            airpulse_catalog_v1_synchronize(
                catalog,
                snapshot.len(),
                Some(copy_test_input),
                Some(fail_test_output)
            ),
            CATALOG_SYNC_RESULT_DELIVERY_FAILED
        );
        TEST_OUTPUT.with(|output| output.borrow_mut().clear());
        assert_eq!(
            airpulse_catalog_v1_get_track_count(catalog, Some(copy_test_output)),
            OK
        );
        let count =
            TEST_OUTPUT.with(|bytes| <[u8; 8]>::try_from(bytes.borrow().as_slice()).unwrap());
        assert_eq!(count, 1u64.to_le_bytes());
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
    }

    #[test]
    fn revisioned_catalog_abi_orders_snapshots_and_preserves_state_on_invalid_input() {
        let owner = airpulse_search_owner_create();
        let catalog = airpulse_catalog_v1_create_for_owner(owner);
        let first = encode_catalog_snapshot(&[encode_catalog_track(
            3,
            "primary-one",
            "revision one",
            "/same/path.mp3",
        )]);
        let second = encode_catalog_snapshot(&[encode_catalog_track(
            3,
            "primary-two",
            "revision two",
            "/same/path.mp3",
        )]);

        assert_eq!(synchronize_v2(catalog, 1, first.clone()), OK);
        assert_eq!(synchronize_v2(catalog, 2, second.clone()), OK);
        assert_eq!(
            synchronize_v2(catalog, 1, first.clone()),
            CATALOG_STALE_REVISION
        );
        assert_eq!(synchronize_v2(catalog, 2, first), CATALOG_STALE_REVISION);

        set_input(1u32.to_le_bytes().to_vec());
        assert_eq!(
            airpulse_catalog_v2_synchronize(
                catalog,
                3,
                4,
                Some(copy_test_input),
                Some(copy_test_output),
            ),
            MALFORMED_INPUT
        );
        TEST_OUTPUT.with(|output| output.borrow_mut().clear());
        assert_eq!(
            airpulse_catalog_v1_get_all_tracks(catalog, Some(copy_test_output)),
            OK
        );
        let unchanged_tracks = TEST_OUTPUT.with(|output| output.borrow().clone());
        assert!(
            unchanged_tracks
                .windows(b"revision two".len())
                .any(|part| part == b"revision two")
        );
        assert!(
            !unchanged_tracks
                .windows(b"revision one".len())
                .any(|part| part == b"revision one")
        );
        assert_eq!(synchronize_v2(catalog, 3, second), OK);
        let revision_counts = TEST_OUTPUT.with(|output| output.borrow().clone());
        assert_eq!(revision_counts.len(), 32);
        assert_eq!(&revision_counts[..8], &3u64.to_le_bytes());

        TEST_OUTPUT.with(|output| output.borrow_mut().clear());
        assert_eq!(
            airpulse_catalog_v1_get_all_tracks(catalog, Some(copy_test_output)),
            OK
        );
        let tracks = TEST_OUTPUT.with(|output| output.borrow().clone());
        assert!(
            tracks
                .windows(b"revision two".len())
                .any(|part| part == b"revision two")
        );
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
    }

    #[test]
    fn revisioned_catalog_callback_failure_reports_applied_and_consumes_revision() {
        let owner = airpulse_search_owner_create();
        let catalog = airpulse_catalog_v1_create_for_owner(owner);
        let snapshot = encode_catalog_snapshot(&[encode_catalog_track(
            2,
            "/music/applied.mp3",
            "Applied",
            "/music/applied.mp3",
        )]);
        set_input(snapshot.clone());
        assert_eq!(
            airpulse_catalog_v2_synchronize(
                catalog,
                1,
                snapshot.len(),
                Some(copy_test_input),
                Some(fail_test_output),
            ),
            CATALOG_SYNC_RESULT_DELIVERY_FAILED
        );
        assert_eq!(synchronize_v2(catalog, 1, snapshot), CATALOG_STALE_REVISION);
        TEST_OUTPUT.with(|output| output.borrow_mut().clear());
        assert_eq!(
            airpulse_catalog_v1_get_track_count(catalog, Some(copy_test_output)),
            OK
        );
        let count =
            TEST_OUTPUT.with(|bytes| <[u8; 8]>::try_from(bytes.borrow().as_slice()).unwrap());
        assert_eq!(count, 1u64.to_le_bytes());
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
    }

    #[test]
    fn lower_concurrent_revision_cannot_replace_an_applied_higher_revision() {
        let owner = airpulse_search_owner_create();
        let catalog = airpulse_catalog_v1_create_for_owner(owner);
        let lower_snapshot = encode_catalog_snapshot(&[encode_catalog_track(
            3,
            "lower",
            "lower revision",
            "/same/path.mp3",
        )]);
        let higher_snapshot = encode_catalog_snapshot(&[encode_catalog_track(
            3,
            "higher",
            "higher revision",
            "/same/path.mp3",
        )]);
        let entered = Arc::new(Barrier::new(2));
        let release = Arc::new(Barrier::new(2));
        let lower_entered = Arc::clone(&entered);
        let lower_release = Arc::clone(&release);
        let lower = thread::spawn(move || {
            set_input(lower_snapshot.clone());
            set_callback_block(lower_entered, lower_release);
            airpulse_catalog_v2_synchronize(
                catalog,
                1,
                lower_snapshot.len(),
                Some(copy_test_input),
                Some(copy_test_output),
            )
        });
        entered.wait();
        assert_eq!(synchronize_v2(catalog, 2, higher_snapshot), OK);
        release.wait();
        assert_eq!(lower.join().unwrap(), CATALOG_STALE_REVISION);

        TEST_OUTPUT.with(|output| output.borrow_mut().clear());
        assert_eq!(
            airpulse_catalog_v1_get_all_tracks(catalog, Some(copy_test_output)),
            OK
        );
        let tracks = TEST_OUTPUT.with(|output| output.borrow().clone());
        assert!(
            tracks
                .windows(b"higher revision".len())
                .any(|part| part == b"higher revision")
        );
        assert!(
            !tracks
                .windows(b"lower revision".len())
                .any(|part| part == b"lower revision")
        );
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
    }

    #[test]
    fn recreated_catalog_accepts_revision_one_again() {
        let owner = airpulse_search_owner_create();
        let snapshot = encode_catalog_snapshot(&[encode_catalog_track(
            3,
            "catalog",
            "new catalog",
            "/catalog.mp3",
        )]);
        let first_catalog = airpulse_catalog_v1_create_for_owner(owner);
        assert_eq!(synchronize_v2(first_catalog, 1, snapshot.clone()), OK);
        assert_eq!(airpulse_catalog_v1_destroy(first_catalog), OK);

        let recreated_catalog = airpulse_catalog_v1_create_for_owner(owner);
        assert_eq!(synchronize_v2(recreated_catalog, 1, snapshot), OK);
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
    }

    #[test]
    fn catalog_abi_supports_crud_alias_resolution_and_snapshot_sync() {
        let owner = airpulse_search_owner_create();
        let catalog = airpulse_catalog_v1_create_for_owner(owner);
        assert_ne!(catalog, 0);

        let first = encode_catalog_track(1, "media-1", "First", "/music/first.mp3");
        set_input(first.clone());
        TEST_OUTPUT.with(|output| output.borrow_mut().clear());
        assert_eq!(
            airpulse_catalog_v1_insert_track(
                catalog,
                first.len(),
                Some(copy_test_input),
                Some(copy_test_output)
            ),
            OK
        );
        let first_id = TEST_OUTPUT
            .with(|bytes| u64::from_le_bytes(bytes.borrow().as_slice().try_into().unwrap()));
        assert_ne!(first_id, 0);

        set_input(b"/music/first.mp3".to_vec());
        TEST_OUTPUT.with(|output| output.borrow_mut().clear());
        assert_eq!(
            airpulse_catalog_v1_resolve_source_id(
                catalog,
                SourceKind::AndroidMediaStore as u32,
                b"/music/first.mp3".len(),
                Some(copy_test_input),
                Some(copy_test_output)
            ),
            CATALOG_NOT_FOUND
        );

        let snapshot = encode_catalog_snapshot(&[
            encode_catalog_track(1, "media-1", "Updated", "/music/first.mp3"),
            encode_catalog_track(2, "/music/second.mp3", "Second", "/music/second.mp3"),
        ]);
        set_input(snapshot.clone());
        TEST_OUTPUT.with(|output| output.borrow_mut().clear());
        assert_eq!(
            airpulse_catalog_v1_synchronize(
                catalog,
                snapshot.len(),
                Some(copy_test_input),
                Some(copy_test_output)
            ),
            OK
        );
        let counts = TEST_OUTPUT.with(|bytes| bytes.borrow().clone());
        assert_eq!(
            counts,
            [1u64.to_le_bytes(), 1u64.to_le_bytes(), 0u64.to_le_bytes()].concat()
        );

        TEST_OUTPUT.with(|output| output.borrow_mut().clear());
        assert_eq!(
            airpulse_catalog_v1_get_track(catalog, first_id, Some(copy_test_output)),
            OK
        );
        let track = TEST_OUTPUT.with(|bytes| bytes.borrow().clone());
        assert_eq!(u64::from_le_bytes(track[..8].try_into().unwrap()), first_id);
        assert!(
            track
                .windows(b"Updated".len())
                .any(|part| part == b"Updated")
        );

        TEST_OUTPUT.with(|output| output.borrow_mut().clear());
        assert_eq!(
            airpulse_catalog_v1_get_track_count(catalog, Some(copy_test_output)),
            OK
        );
        let count =
            TEST_OUTPUT.with(|bytes| <[u8; 8]>::try_from(bytes.borrow().as_slice()).unwrap());
        assert_eq!(count, 2u64.to_le_bytes());

        let alias_record = encode_catalog_track_with_alias(
            SourceKind::MacOsFile as u32,
            "/file/first.mp3",
            SourceKind::MacOsFile as u32,
            "/music/first.mp3",
            "Alias",
            "/file/first.mp3",
        );
        set_input(alias_record.clone());
        assert_eq!(
            airpulse_catalog_v1_insert_track(
                catalog,
                alias_record.len(),
                Some(copy_test_input),
                Some(copy_test_output)
            ),
            OK
        );
        let alias_id = TEST_OUTPUT
            .with(|bytes| u64::from_le_bytes(bytes.borrow().as_slice().try_into().unwrap()));
        assert_ne!(alias_id, first_id);

        set_input(b"/music/first.mp3".to_vec());
        TEST_OUTPUT.with(|output| output.borrow_mut().clear());
        assert_eq!(
            airpulse_catalog_v1_resolve_source_id(
                catalog,
                SourceKind::MacOsFile as u32,
                b"/music/first.mp3".len(),
                Some(copy_test_input),
                Some(copy_test_output)
            ),
            OK
        );
        assert_eq!(
            TEST_OUTPUT.with(|bytes| {
                u64::from_le_bytes(bytes.borrow().as_slice().try_into().unwrap())
            }),
            alias_id
        );

        assert_eq!(airpulse_catalog_v1_remove_track(catalog, alias_id), OK);
        assert_eq!(
            airpulse_catalog_v1_remove_track(catalog, alias_id),
            CATALOG_NOT_FOUND
        );
        assert_eq!(airpulse_catalog_v1_clear_catalog(catalog), OK);
        assert_eq!(
            airpulse_catalog_v1_get_track_count(catalog, Some(copy_test_output)),
            OK
        );
        let count =
            TEST_OUTPUT.with(|bytes| <[u8; 8]>::try_from(bytes.borrow().as_slice()).unwrap());
        assert_eq!(count, 0u64.to_le_bytes());
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
        assert_eq!(airpulse_catalog_v1_destroy(catalog), INVALID_ARGUMENT);
    }

    #[test]
    fn catalog_abi_rejects_invalid_inputs_and_releases_resources() {
        let owner = airpulse_search_owner_create();
        let catalog = airpulse_catalog_v1_create_for_owner(owner);
        let invalid_kind = encode_catalog_track(99, "external", "Bad", "/bad.mp3");
        set_input(invalid_kind.clone());
        assert_eq!(
            airpulse_catalog_v1_insert_track(
                catalog,
                invalid_kind.len(),
                Some(copy_test_input),
                Some(copy_test_output)
            ),
            CATALOG_INVALID_SOURCE
        );
        let mut invalid_utf8 = encode_catalog_track(1, "external", "Bad", "/bad.mp3");
        invalid_utf8[8] = 0xff;
        set_input(invalid_utf8.clone());
        assert_eq!(
            airpulse_catalog_v1_insert_track(
                catalog,
                invalid_utf8.len(),
                Some(copy_test_input),
                Some(copy_test_output)
            ),
            INVALID_UTF8
        );
        let malformed = 1u32.to_le_bytes().to_vec();
        set_input(malformed.clone());
        assert_eq!(
            airpulse_catalog_v1_insert_track(
                catalog,
                malformed.len(),
                Some(copy_test_input),
                Some(copy_test_output)
            ),
            MALFORMED_INPUT
        );
        assert_eq!(
            airpulse_catalog_v1_insert_track(catalog, 0, None, Some(copy_test_output)),
            INVALID_ARGUMENT
        );
        let valid = encode_catalog_track(1, "valid", "Valid", "/valid.mp3");
        set_input(valid.clone());
        assert_eq!(
            airpulse_catalog_v1_insert_track(
                catalog,
                valid.len(),
                Some(copy_test_input),
                Some(fail_test_output)
            ),
            CALLBACK_FAILED
        );
        TEST_OUTPUT.with(|output| output.borrow_mut().clear());
        assert_eq!(
            airpulse_catalog_v1_get_track_count(catalog, Some(copy_test_output)),
            OK
        );
        let count =
            TEST_OUTPUT.with(|bytes| <[u8; 8]>::try_from(bytes.borrow().as_slice()).unwrap());
        assert_eq!(count, 0u64.to_le_bytes());
        assert_eq!(
            airpulse_catalog_v1_get_track(catalog, u64::MAX, Some(copy_test_output)),
            CATALOG_NOT_FOUND
        );
        assert_eq!(airpulse_catalog_v1_destroy(catalog), OK);
        assert_eq!(
            airpulse_catalog_v1_get_track_count(catalog, Some(copy_test_output)),
            INVALID_ARGUMENT
        );
        assert_eq!(airpulse_search_owner_destroy(owner), OK);
    }
}
