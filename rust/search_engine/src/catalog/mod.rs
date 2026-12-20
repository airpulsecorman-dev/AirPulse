mod errors;
mod identity;
mod models;
mod operations;

pub use errors::CatalogError;
pub use identity::{SourceId, SourceKind, TrackId, TrackSource};
pub use models::{CatalogSyncResult, NewTrack, Track, TrackMetadata};
pub use operations::Catalog;
