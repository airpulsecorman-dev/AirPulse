mod errors;
mod errors_v3;
mod identity;
mod identity_v3;
mod models;
mod models_v3;
mod operations;
mod publisher_v3;
mod snapshot_v3;

pub use errors::CatalogError;
pub use errors_v3::{CatalogV3Error, RevisionKind};
pub use identity::{IdentityResolution, SourceId, SourceKind, TrackId, TrackSource};
pub use identity_v3::{IdentityResolutionV3, SourceIdentity, TrackIdV3};
pub use models::{CatalogSyncResult, NewTrack, Track, TrackMetadata};
pub use models_v3::{CatalogSnapshotV3, TrackCandidateV3, TrackV3};
pub use operations::Catalog;
pub use publisher_v3::CatalogPublisherV3;
