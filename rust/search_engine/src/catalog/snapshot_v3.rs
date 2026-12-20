use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use super::errors_v3::CatalogV3Error;
use super::identity_v3::{IdentityResolutionV3, SourceIdentity, TrackIdV3};
use super::models_v3::{CatalogSnapshotV3, TrackCandidateV3, TrackV3};

const MAX_TRACKS: usize = 1_000_000;
const MAX_CATALOG_BYTES: usize = 256 * 1024 * 1024;
const MAX_ALIASES: usize = MAX_TRACKS;

#[derive(Clone, Copy)]
pub(super) struct CandidateLimits {
    pub(super) max_tracks: usize,
    pub(super) max_aliases: usize,
    pub(super) max_catalog_bytes: usize,
}

pub(super) const PRODUCTION_LIMITS: CandidateLimits = CandidateLimits {
    max_tracks: MAX_TRACKS,
    max_aliases: MAX_ALIASES,
    max_catalog_bytes: MAX_CATALOG_BYTES,
};

pub(super) fn validate_candidates_with_limits(
    mut candidates: Vec<TrackCandidateV3>,
    limits: CandidateLimits,
) -> Result<Vec<TrackCandidateV3>, CatalogV3Error> {
    validate_track_count(candidates.len(), limits.max_tracks)?;

    let mut total_bytes = 0usize;
    let mut total_aliases = 0usize;
    let mut primary_identities = HashSet::new();
    primary_identities
        .try_reserve(candidates.len())
        .map_err(|_| CatalogV3Error::AllocationFailed)?;

    for candidate in &mut candidates {
        validate_identity(
            &candidate.primary_identity,
            &mut total_bytes,
            limits.max_catalog_bytes,
        )?;
        if !primary_identities.insert(
            candidate
                .primary_identity
                .try_clone()
                .map_err(|_| CatalogV3Error::AllocationFailed)?,
        ) {
            return Err(CatalogV3Error::DuplicatePrimaryIdentity);
        }

        total_aliases = add_aliases(total_aliases, candidate.aliases.len(), limits.max_aliases)?;
        let mut aliases = HashSet::new();
        aliases
            .try_reserve(candidate.aliases.len())
            .map_err(|_| CatalogV3Error::AllocationFailed)?;
        for alias in &candidate.aliases {
            validate_identity(alias, &mut total_bytes, limits.max_catalog_bytes)?;
            if alias == &candidate.primary_identity
                || !aliases.insert(
                    alias
                        .try_clone()
                        .map_err(|_| CatalogV3Error::AllocationFailed)?,
                )
            {
                return Err(CatalogV3Error::DuplicateAliasIdentity);
            }
        }
        candidate.aliases.sort_unstable();

        if candidate.duration_ms < 0 || candidate.track_number < 0 {
            return Err(CatalogV3Error::InvalidMetadata);
        }
        for value in [
            candidate.title.as_str(),
            candidate.artist.as_str(),
            candidate.album.as_str(),
            candidate.search_title.as_str(),
            candidate.search_artist.as_str(),
            candidate.search_album.as_str(),
            candidate.file_ref.as_str(),
        ] {
            add_bytes(&mut total_bytes, value.len(), limits.max_catalog_bytes)?;
        }
        if let Some(artwork_ref) = &candidate.artwork_ref {
            add_bytes(
                &mut total_bytes,
                artwork_ref.len(),
                limits.max_catalog_bytes,
            )?;
        }
    }

    candidates.sort_unstable_by_key(|candidate| candidate.ordinal);
    for (index, candidate) in candidates.iter().enumerate() {
        let expected = u64::try_from(index).map_err(|_| CatalogV3Error::InvalidOrdinal)?;
        if candidate.ordinal != expected {
            return Err(CatalogV3Error::InvalidOrdinal);
        }
    }
    Ok(candidates)
}

fn validate_track_count(count: usize, maximum: usize) -> Result<(), CatalogV3Error> {
    if count > maximum {
        return Err(CatalogV3Error::TooManyTracks);
    }
    Ok(())
}

fn add_aliases(total: usize, aliases: usize, maximum: usize) -> Result<usize, CatalogV3Error> {
    let total = total
        .checked_add(aliases)
        .ok_or(CatalogV3Error::CatalogTooLarge)?;
    if total > maximum {
        return Err(CatalogV3Error::CatalogTooLarge);
    }
    Ok(total)
}

fn validate_identity(
    identity: &SourceIdentity,
    total_bytes: &mut usize,
    max_catalog_bytes: usize,
) -> Result<(), CatalogV3Error> {
    if identity.is_empty() {
        return Err(CatalogV3Error::EmptySourceIdentity);
    }
    add_bytes(total_bytes, identity.value().len(), max_catalog_bytes)
}

fn add_bytes(
    total: &mut usize,
    bytes: usize,
    max_catalog_bytes: usize,
) -> Result<(), CatalogV3Error> {
    let next = total
        .checked_add(bytes)
        .ok_or(CatalogV3Error::CatalogTooLarge)?;
    if next > max_catalog_bytes {
        return Err(CatalogV3Error::CatalogTooLarge);
    }
    *total = next;
    Ok(())
}

pub(super) fn canonical_content_matches(
    current: &CatalogSnapshotV3,
    candidates: &[TrackCandidateV3],
) -> bool {
    current.tracks.len() == candidates.len()
        && current
            .tracks
            .iter()
            .zip(candidates)
            .all(|(track, candidate)| {
                track.ordinal == candidate.ordinal
                    && track.primary_identity == candidate.primary_identity
                    && track.aliases.as_slice() == candidate.aliases.as_slice()
                    && track.title == candidate.title
                    && track.artist == candidate.artist
                    && track.album == candidate.album
                    && track.search_title == candidate.search_title
                    && track.search_artist == candidate.search_artist
                    && track.search_album == candidate.search_album
                    && track.file_ref == candidate.file_ref
                    && track.duration_ms == candidate.duration_ms
                    && track.track_number == candidate.track_number
                    && track.artwork_ref == candidate.artwork_ref
                    && track.date_added_ms == candidate.date_added_ms
            })
}

pub(super) fn build_snapshot(
    sync_revision: u64,
    catalog_revision: u64,
    candidates: Vec<TrackCandidateV3>,
    ids: Vec<TrackIdV3>,
) -> Result<Arc<CatalogSnapshotV3>, CatalogV3Error> {
    let mut primary_index = HashMap::new();
    primary_index
        .try_reserve(candidates.len())
        .map_err(|_| CatalogV3Error::AllocationFailed)?;

    let alias_count = candidates.iter().try_fold(0usize, |total, candidate| {
        total.checked_add(candidate.aliases.len())
    });
    let Some(alias_count) = alias_count else {
        return Err(CatalogV3Error::CatalogTooLarge);
    };
    let mut alias_index: HashMap<SourceIdentity, Vec<usize>> = HashMap::new();
    alias_index
        .try_reserve(alias_count)
        .map_err(|_| CatalogV3Error::AllocationFailed)?;

    let mut tracks = Vec::new();
    tracks
        .try_reserve_exact(candidates.len())
        .map_err(|_| CatalogV3Error::AllocationFailed)?;
    for (index, (candidate, id)) in candidates.into_iter().zip(ids).enumerate() {
        primary_index.insert(
            candidate
                .primary_identity
                .try_clone()
                .map_err(|_| CatalogV3Error::AllocationFailed)?,
            index,
        );
        for alias in &candidate.aliases {
            let key = alias
                .try_clone()
                .map_err(|_| CatalogV3Error::AllocationFailed)?;
            let indices = alias_index.entry(key).or_default();
            indices
                .try_reserve(1)
                .map_err(|_| CatalogV3Error::AllocationFailed)?;
            indices.push(index);
        }
        tracks.push(TrackV3 {
            id,
            primary_identity: candidate.primary_identity,
            aliases: candidate.aliases,
            ordinal: candidate.ordinal,
            title: candidate.title,
            artist: candidate.artist,
            album: candidate.album,
            search_title: candidate.search_title,
            search_artist: candidate.search_artist,
            search_album: candidate.search_album,
            file_ref: candidate.file_ref,
            duration_ms: candidate.duration_ms,
            track_number: candidate.track_number,
            artwork_ref: candidate.artwork_ref,
            date_added_ms: candidate.date_added_ms,
        });
    }

    Ok(Arc::new(CatalogSnapshotV3 {
        sync_revision,
        catalog_revision,
        tracks,
        primary_index,
        alias_index,
    }))
}

pub(super) fn try_reserve<T>(values: &mut Vec<T>, additional: usize) -> Result<(), CatalogV3Error> {
    values
        .try_reserve(additional)
        .map_err(|_| CatalogV3Error::AllocationFailed)
}

pub(super) fn resolve_identity(
    snapshot: &CatalogSnapshotV3,
    identity: &SourceIdentity,
) -> IdentityResolutionV3 {
    if let Some(index) = snapshot.primary_index.get(identity) {
        return IdentityResolutionV3::Resolved(snapshot.tracks[*index].id);
    }
    match snapshot.alias_index.get(identity) {
        None => IdentityResolutionV3::NotFound,
        Some(indices) if indices.len() == 1 => {
            IdentityResolutionV3::Resolved(snapshot.tracks[indices[0]].id)
        }
        Some(indices) => IdentityResolutionV3::Ambiguous(
            indices
                .iter()
                .map(|index| snapshot.tracks[*index].id)
                .collect(),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn production_limits_accept_exact_boundaries_and_reject_one_over() {
        assert!(validate_track_count(MAX_TRACKS, MAX_TRACKS).is_ok());
        assert_eq!(
            validate_track_count(MAX_TRACKS + 1, MAX_TRACKS),
            Err(CatalogV3Error::TooManyTracks)
        );

        assert_eq!(add_aliases(0, MAX_ALIASES, MAX_ALIASES), Ok(MAX_ALIASES));
        assert_eq!(
            add_aliases(MAX_ALIASES, 1, MAX_ALIASES),
            Err(CatalogV3Error::CatalogTooLarge)
        );

        let mut bytes = MAX_CATALOG_BYTES - 1;
        assert!(add_bytes(&mut bytes, 1, MAX_CATALOG_BYTES).is_ok());
        assert_eq!(bytes, MAX_CATALOG_BYTES);
        assert_eq!(
            add_bytes(&mut bytes, 1, MAX_CATALOG_BYTES),
            Err(CatalogV3Error::CatalogTooLarge)
        );
    }

    #[test]
    fn reservation_capacity_overflow_is_reported_without_allocating() {
        let mut values = Vec::<u8>::new();
        assert_eq!(
            try_reserve(&mut values, usize::MAX),
            Err(CatalogV3Error::AllocationFailed)
        );
        assert!(values.is_empty());
    }
}
