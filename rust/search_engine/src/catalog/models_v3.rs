use std::collections::HashMap;

use super::identity_v3::{SourceIdentity, TrackIdV3};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrackCandidateV3 {
    pub primary_identity: SourceIdentity,
    pub aliases: Vec<SourceIdentity>,
    pub ordinal: u64,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub search_title: String,
    pub search_artist: String,
    pub search_album: String,
    pub file_ref: String,
    pub duration_ms: i64,
    pub track_number: i64,
    pub artwork_ref: Option<String>,
    pub date_added_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrackV3 {
    pub(super) id: TrackIdV3,
    pub(super) primary_identity: SourceIdentity,
    pub(super) aliases: Box<[SourceIdentity]>,
    pub(super) ordinal: u64,
    pub(super) title: String,
    pub(super) artist: String,
    pub(super) album: String,
    pub(super) search_title: String,
    pub(super) search_artist: String,
    pub(super) search_album: String,
    pub(super) file_ref: String,
    pub(super) duration_ms: i64,
    pub(super) track_number: i64,
    pub(super) artwork_ref: Option<String>,
    pub(super) date_added_ms: Option<i64>,
}

impl TrackV3 {
    pub fn id(&self) -> TrackIdV3 {
        self.id
    }

    pub fn primary_identity(&self) -> &SourceIdentity {
        &self.primary_identity
    }

    pub fn aliases(&self) -> &[SourceIdentity] {
        &self.aliases
    }

    pub fn ordinal(&self) -> u64 {
        self.ordinal
    }

    pub fn title(&self) -> &str {
        &self.title
    }

    pub fn artist(&self) -> &str {
        &self.artist
    }

    pub fn album(&self) -> &str {
        &self.album
    }

    pub fn search_title(&self) -> &str {
        &self.search_title
    }

    pub fn search_artist(&self) -> &str {
        &self.search_artist
    }

    pub fn search_album(&self) -> &str {
        &self.search_album
    }

    pub fn file_ref(&self) -> &str {
        &self.file_ref
    }

    pub fn duration_ms(&self) -> i64 {
        self.duration_ms
    }

    pub fn track_number(&self) -> i64 {
        self.track_number
    }

    pub fn artwork_ref(&self) -> Option<&str> {
        self.artwork_ref.as_deref()
    }

    pub fn date_added_ms(&self) -> Option<i64> {
        self.date_added_ms
    }
}

#[derive(Debug, Clone)]
pub struct CatalogSnapshotV3 {
    pub(super) sync_revision: u64,
    pub(super) catalog_revision: u64,
    pub(super) tracks: Box<[TrackV3]>,
    pub(super) primary_index: HashMap<SourceIdentity, usize>,
    pub(super) alias_index: HashMap<SourceIdentity, Box<[usize]>>,
}

impl CatalogSnapshotV3 {
    pub fn sync_revision(&self) -> u64 {
        self.sync_revision
    }

    pub fn catalog_revision(&self) -> u64 {
        self.catalog_revision
    }

    pub fn tracks(&self) -> &[TrackV3] {
        &self.tracks
    }

    pub fn track_count(&self) -> usize {
        self.tracks.len()
    }
}
