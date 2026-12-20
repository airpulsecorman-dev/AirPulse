use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use super::errors_v3::CatalogV3Error;
use super::identity_v3::{IdentityResolutionV3, SourceIdentity, TrackIdV3};
use super::models_v3::{CatalogSnapshotV3, TrackCandidateV3, TrackV3};

const MAX_TRACKS: usize = 1_000_000;
const MAX_CATALOG_BYTES: usize = 256 * 1024 * 1024;

pub(super) fn validate_candidates(
    mut candidates: Vec<TrackCandidateV3>,
) -> Result<Vec<TrackCandidateV3>, CatalogV3Error> {
    if candidates.len() > MAX_TRACKS {
        return Err(CatalogV3Error::TooManyTracks);
    }

    let mut total_bytes = 0usize;
    let mut total_aliases = 0usize;
    let mut primary_identities = HashSet::new();
    primary_identities
        .try_reserve(candidates.len())
        .map_err(|_| CatalogV3Error::CatalogTooLarge)?;

    for candidate in &mut candidates {
        validate_identity(&candidate.primary_identity, &mut total_bytes)?;
        if !primary_identities.insert(candidate.primary_identity.clone()) {
            return Err(CatalogV3Error::DuplicatePrimaryIdentity);
        }

        let mut aliases = HashSet::new();
        total_aliases = total_aliases
            .checked_add(candidate.aliases.len())
            .ok_or(CatalogV3Error::CatalogTooLarge)?;
        if total_aliases > MAX_TRACKS {
            return Err(CatalogV3Error::CatalogTooLarge);
        }
        aliases
            .try_reserve(candidate.aliases.len())
            .map_err(|_| CatalogV3Error::CatalogTooLarge)?;
        for alias in &candidate.aliases {
            validate_identity(alias, &mut total_bytes)?;
            if alias == &candidate.primary_identity || !aliases.insert(alias.clone()) {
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
            add_bytes(&mut total_bytes, value.len())?;
        }
        if let Some(artwork_ref) = &candidate.artwork_ref {
            add_bytes(&mut total_bytes, artwork_ref.len())?;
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

fn validate_identity(
    identity: &SourceIdentity,
    total_bytes: &mut usize,
) -> Result<(), CatalogV3Error> {
    if identity.is_empty() {
        return Err(CatalogV3Error::EmptySourceIdentity);
    }
    add_bytes(total_bytes, identity.value().len())
}

fn add_bytes(total: &mut usize, bytes: usize) -> Result<(), CatalogV3Error> {
    *total = total
        .checked_add(bytes)
        .ok_or(CatalogV3Error::CatalogTooLarge)?;
    if *total > MAX_CATALOG_BYTES {
        return Err(CatalogV3Error::CatalogTooLarge);
    }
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
                    && track.aliases.as_ref() == candidate.aliases.as_slice()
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
        .map_err(|_| CatalogV3Error::CatalogTooLarge)?;

    let alias_count = candidates.iter().try_fold(0usize, |total, candidate| {
        total.checked_add(candidate.aliases.len())
    });
    let Some(alias_count) = alias_count else {
        return Err(CatalogV3Error::CatalogTooLarge);
    };
    let mut alias_index: HashMap<SourceIdentity, Vec<usize>> = HashMap::new();
    alias_index
        .try_reserve(alias_count)
        .map_err(|_| CatalogV3Error::CatalogTooLarge)?;

    let mut tracks = Vec::new();
    tracks
        .try_reserve_exact(candidates.len())
        .map_err(|_| CatalogV3Error::CatalogTooLarge)?;
    for (index, (candidate, id)) in candidates.into_iter().zip(ids).enumerate() {
        primary_index.insert(candidate.primary_identity.clone(), index);
        for alias in &candidate.aliases {
            alias_index.entry(alias.clone()).or_default().push(index);
        }
        tracks.push(TrackV3 {
            id,
            primary_identity: candidate.primary_identity,
            aliases: candidate.aliases.into_boxed_slice(),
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

    let alias_index = alias_index
        .into_iter()
        .map(|(identity, indices)| (identity, indices.into_boxed_slice()))
        .collect();
    Ok(Arc::new(CatalogSnapshotV3 {
        sync_revision,
        catalog_revision,
        tracks: tracks.into_boxed_slice(),
        primary_index,
        alias_index,
    }))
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
