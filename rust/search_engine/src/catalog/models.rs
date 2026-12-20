use super::identity::{TrackId, TrackSource};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrackMetadata {
    pub title: String,
    pub artist: String,
    pub album: String,
    pub file_ref: String,
    pub duration_ms: i64,
    pub artwork_ref: Option<String>,
    pub track_number: i64,
    pub date_added_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NewTrack {
    pub source: TrackSource,
    pub metadata: TrackMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Track {
    pub id: TrackId,
    pub source: TrackSource,
    pub metadata: TrackMetadata,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct CatalogSyncResult {
    pub inserted: usize,
    pub updated: usize,
    pub removed: usize,
}
