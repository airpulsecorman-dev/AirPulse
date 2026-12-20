#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RevisionKind {
    Sync,
    Catalog,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CatalogV3Error {
    EmptySourceIdentity,
    DuplicatePrimaryIdentity,
    DuplicateAliasIdentity,
    InvalidOrdinal,
    InvalidMetadata,
    TooManyTracks,
    CatalogTooLarge,
    AllocationFailed,
    StaleSyncRevision,
    RevisionOverflow(RevisionKind),
    TrackIdExhausted,
    LockPoisoned,
}
