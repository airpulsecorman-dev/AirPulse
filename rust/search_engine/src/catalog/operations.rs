use std::collections::{BTreeMap, HashMap, HashSet};

use super::errors::CatalogError;
use super::identity::{SourceId, TrackId};
use super::models::{CatalogSyncResult, NewTrack, Track};

#[derive(Debug, Default)]
pub struct Catalog {
    tracks: BTreeMap<TrackId, Track>,
    primary_ids: HashMap<SourceId, TrackId>,
    alias_ids: HashMap<SourceId, HashSet<TrackId>>,
    next_track_id: u64,
    last_sync_revision: u64,
}

impl Catalog {
    pub fn insert_track(&mut self, new_track: NewTrack) -> Result<TrackId, CatalogError> {
        validate_source(&new_track)?;
        if self.primary_ids.contains_key(&new_track.source.primary) {
            return Err(CatalogError::AlreadyExists);
        }
        let id = self.allocate_id()?;
        self.add_track(Track {
            id,
            source: new_track.source,
            metadata: new_track.metadata,
        });
        Ok(id)
    }

    pub fn update_track(&mut self, id: TrackId, new_track: NewTrack) -> Result<(), CatalogError> {
        let identities = validate_source(&new_track)?;
        let current = self.tracks.get(&id).ok_or(CatalogError::NotFound)?;
        if let Some(owner) = self.primary_ids.get(&new_track.source.primary) {
            if *owner != id {
                return Err(CatalogError::DuplicateSource);
            }
        }
        let previous = current.source.identities().cloned().collect::<Vec<_>>();
        self.primary_ids.remove(&current.source.primary);
        for source_id in previous {
            if source_id == current.source.primary {
                continue;
            }
            if let Some(owners) = self.alias_ids.get_mut(&source_id) {
                owners.remove(&id);
                if owners.is_empty() {
                    self.alias_ids.remove(&source_id);
                }
            }
        }
        self.primary_ids
            .insert(new_track.source.primary.clone(), id);
        for source_id in identities.iter().skip(1) {
            if source_id == &new_track.source.primary {
                continue;
            }
            self.alias_ids
                .entry(source_id.clone())
                .or_default()
                .insert(id);
        }
        self.tracks.insert(
            id,
            Track {
                id,
                source: new_track.source,
                metadata: new_track.metadata,
            },
        );
        Ok(())
    }

    pub fn remove_track(&mut self, id: TrackId) -> Result<Track, CatalogError> {
        let track = self.tracks.remove(&id).ok_or(CatalogError::NotFound)?;
        self.primary_ids.remove(&track.source.primary);
        for source_id in track.source.aliases.iter() {
            if let Some(owners) = self.alias_ids.get_mut(source_id) {
                owners.remove(&id);
                if owners.is_empty() {
                    self.alias_ids.remove(source_id);
                }
            }
        }
        Ok(track)
    }

    pub fn get_track(&self, id: TrackId) -> Option<Track> {
        self.tracks.get(&id).cloned()
    }

    pub fn get_all_tracks(&self) -> Vec<Track> {
        self.tracks.values().cloned().collect()
    }

    pub fn get_track_count(&self) -> usize {
        self.tracks.len()
    }

    pub fn clear_catalog(&mut self) {
        self.tracks.clear();
        self.primary_ids.clear();
        self.alias_ids.clear();
    }

    pub fn resolve_source_id(&self, id: &SourceId) -> super::identity::IdentityResolution {
        if let Some(track_id) = self.primary_ids.get(id) {
            return super::identity::IdentityResolution::Resolved(*track_id);
        }
        match self.alias_ids.get(id) {
            None => super::identity::IdentityResolution::NotFound,
            Some(owners) if owners.len() == 1 => {
                super::identity::IdentityResolution::Resolved(*owners.iter().next().unwrap())
            }
            Some(owners) => {
                let mut candidates = owners.iter().copied().collect::<Vec<_>>();
                candidates.sort();
                super::identity::IdentityResolution::Ambiguous(candidates)
            }
        }
    }

    pub fn synchronize(
        &mut self,
        records: Vec<NewTrack>,
    ) -> Result<CatalogSyncResult, CatalogError> {
        let prepared = Self::prepare_records(records)?;
        self.apply_prepared(prepared)
    }

    pub fn synchronize_at_revision(
        &mut self,
        revision: u64,
        records: Vec<NewTrack>,
    ) -> Result<CatalogSyncResult, CatalogError> {
        let prepared = Self::prepare_records(records)?;
        if revision <= self.last_sync_revision {
            return Err(CatalogError::StaleRevision);
        }
        let result = self.apply_prepared(prepared)?;
        self.last_sync_revision = revision;
        Ok(result)
    }

    pub fn last_sync_revision(&self) -> u64 {
        self.last_sync_revision
    }

    fn prepare_records(
        records: Vec<NewTrack>,
    ) -> Result<Vec<(NewTrack, Vec<SourceId>)>, CatalogError> {
        let mut unique_primary_ids = HashSet::new();
        let mut prepared = Vec::with_capacity(records.len());
        for record in records {
            let identities = validate_source(&record)?;
            if !unique_primary_ids.insert(record.source.primary.clone()) {
                return Err(CatalogError::DuplicateSource);
            }
            prepared.push((record, identities));
        }
        Ok(prepared)
    }

    fn apply_prepared(
        &mut self,
        prepared: Vec<(NewTrack, Vec<SourceId>)>,
    ) -> Result<CatalogSyncResult, CatalogError> {
        let mut next_track_id = self.next_track_id;
        let mut used_ids = HashSet::new();
        let mut tracks = BTreeMap::new();
        let mut primary_ids = HashMap::new();
        let mut alias_ids: HashMap<SourceId, HashSet<TrackId>> = HashMap::new();
        let mut result = CatalogSyncResult::default();

        for (record, identities) in prepared {
            let existing_id = self
                .primary_ids
                .get(&record.source.primary)
                .copied()
                .filter(|id| used_ids.insert(*id));
            let id = match existing_id {
                Some(id) => {
                    if self.tracks.get(&id).is_some_and(|existing| {
                        existing.source != record.source || existing.metadata != record.metadata
                    }) {
                        result.updated += 1;
                    }
                    id
                }
                None => {
                    next_track_id = next_track_id
                        .checked_add(1)
                        .ok_or(CatalogError::IdExhausted)?;
                    result.inserted += 1;
                    TrackId(next_track_id)
                }
            };
            primary_ids.insert(record.source.primary.clone(), id);
            for source_id in identities.iter().skip(1) {
                if source_id != &record.source.primary {
                    alias_ids.entry(source_id.clone()).or_default().insert(id);
                }
            }
            tracks.insert(
                id,
                Track {
                    id,
                    source: record.source,
                    metadata: record.metadata,
                },
            );
        }
        result.removed = self.tracks.len().saturating_sub(used_ids.len());

        self.tracks = tracks;
        self.primary_ids = primary_ids;
        self.alias_ids = alias_ids;
        self.next_track_id = next_track_id;
        Ok(result)
    }

    fn allocate_id(&mut self) -> Result<TrackId, CatalogError> {
        self.next_track_id = self
            .next_track_id
            .checked_add(1)
            .ok_or(CatalogError::IdExhausted)?;
        Ok(TrackId(self.next_track_id))
    }

    fn add_track(&mut self, track: Track) {
        self.primary_ids
            .insert(track.source.primary.clone(), track.id);
        for source_id in track.source.aliases.iter() {
            if source_id != &track.source.primary {
                self.alias_ids
                    .entry(source_id.clone())
                    .or_default()
                    .insert(track.id);
            }
        }
        self.tracks.insert(track.id, track);
    }
}

fn validate_source(new_track: &NewTrack) -> Result<Vec<SourceId>, CatalogError> {
    let mut identities = Vec::with_capacity(new_track.source.aliases.len() + 1);
    let mut seen = HashSet::new();
    for source_id in new_track.source.identities() {
        if source_id.value.is_empty() {
            return Err(CatalogError::InvalidSource);
        }
        if seen.insert(source_id.clone()) {
            identities.push(source_id.clone());
        }
    }
    Ok(identities)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog::{IdentityResolution, SourceId, SourceKind, TrackMetadata, TrackSource};
    use std::sync::{Arc, Barrier};
    use std::thread;

    fn record(kind: SourceKind, source: &str, title: &str) -> NewTrack {
        NewTrack {
            source: TrackSource::new(SourceId::new(kind, source), Vec::new()),
            metadata: TrackMetadata {
                title: title.into(),
                artist: "artist".into(),
                album: "album".into(),
                file_ref: format!("/{source}.mp3"),
                duration_ms: 1000,
                artwork_ref: None,
                track_number: 0,
                date_added_ms: None,
            },
        }
    }

    #[test]
    fn insert_get_update_remove_and_clear() {
        let mut catalog = Catalog::default();
        let first = catalog
            .insert_track(record(SourceKind::AndroidMediaStore, "42", "old"))
            .unwrap();
        assert_eq!(catalog.get_track_count(), 1);
        assert_eq!(catalog.get_track(first).unwrap().metadata.title, "old");
        assert_eq!(catalog.get_all_tracks().len(), 1);

        let updated = record(SourceKind::AndroidMediaStore, "42", "new");
        catalog.update_track(first, updated.clone()).unwrap();
        catalog.update_track(first, updated).unwrap();
        assert_eq!(catalog.get_track(first).unwrap().metadata.title, "new");

        let removed = catalog.remove_track(first).unwrap();
        assert_eq!(removed.id, first);
        assert_eq!(catalog.get_track_count(), 0);
        assert!(catalog.get_track(first).is_none());
        assert_eq!(catalog.remove_track(first), Err(CatalogError::NotFound));

        catalog
            .insert_track(record(SourceKind::MacOsFile, "/music/a.mp3", "a"))
            .unwrap();
        catalog.clear_catalog();
        assert_eq!(catalog.get_track_count(), 0);
    }

    #[test]
    fn source_kind_prevents_collisions_and_aliases_resolve() {
        let mut catalog = Catalog::default();
        let android = NewTrack {
            source: TrackSource::new(
                SourceId::new(SourceKind::AndroidMediaStore, "same"),
                vec![SourceId::new(SourceKind::FilePicker, "picker-id")],
            ),
            ..record(SourceKind::AndroidMediaStore, "same", "song")
        };
        let android_id = catalog.insert_track(android).unwrap();
        let mac_id = catalog
            .insert_track(record(SourceKind::MacOsFile, "same", "song"))
            .unwrap();
        assert_ne!(android_id, mac_id);
        assert_eq!(
            catalog.resolve_source_id(&SourceId::new(SourceKind::AndroidMediaStore, "same")),
            IdentityResolution::Resolved(android_id)
        );
        assert_eq!(
            catalog.resolve_source_id(&SourceId::new(SourceKind::FilePicker, "picker-id")),
            IdentityResolution::Resolved(android_id)
        );
    }

    #[test]
    fn duplicate_source_and_invalid_updates_are_atomic() {
        let mut catalog = Catalog::default();
        let first = catalog
            .insert_track(record(SourceKind::FilePicker, "first", "original"))
            .unwrap();
        catalog
            .insert_track(record(SourceKind::FilePicker, "second", "second"))
            .unwrap();

        assert_eq!(
            catalog.insert_track(record(SourceKind::FilePicker, "first", "duplicate")),
            Err(CatalogError::AlreadyExists)
        );
        assert_eq!(
            catalog.update_track(first, record(SourceKind::FilePicker, "second", "conflict")),
            Err(CatalogError::DuplicateSource)
        );
        assert_eq!(catalog.get_track(first).unwrap().metadata.title, "original");
        assert_eq!(
            catalog.update_track(
                TrackId(u64::MAX),
                record(SourceKind::FilePicker, "third", "missing")
            ),
            Err(CatalogError::NotFound)
        );
        assert_eq!(catalog.get_track_count(), 2);
    }

    #[test]
    fn sync_is_transactional_and_reports_insert_update_remove() {
        let mut catalog = Catalog::default();
        catalog
            .insert_track(record(SourceKind::AndroidMediaStore, "1", "one"))
            .unwrap();
        let result = catalog
            .synchronize(vec![
                record(SourceKind::AndroidMediaStore, "1", "updated"),
                record(SourceKind::MacOsFile, "/two.mp3", "two"),
            ])
            .unwrap();
        assert_eq!(
            result,
            CatalogSyncResult {
                inserted: 1,
                updated: 1,
                removed: 0
            }
        );
        let before = catalog.get_all_tracks();
        assert_eq!(
            catalog.synchronize(vec![
                record(SourceKind::AndroidMediaStore, "duplicate", "a"),
                record(SourceKind::AndroidMediaStore, "duplicate", "b"),
            ]),
            Err(CatalogError::DuplicateSource)
        );
        assert_eq!(catalog.get_all_tracks(), before);
        let result = catalog.synchronize(Vec::new()).unwrap();
        assert_eq!(result.removed, 2);
        assert_eq!(catalog.get_track_count(), 0);
    }

    #[test]
    fn shared_aliases_are_ambiguous_and_primary_identity_has_precedence() {
        let mut catalog = Catalog::default();
        let shared = SourceId::new(SourceKind::FilePicker, "/music/shared.mp3");
        let first = catalog
            .insert_track(NewTrack {
                source: TrackSource::new(
                    SourceId::new(SourceKind::FilePicker, "first"),
                    vec![shared.clone()],
                ),
                ..record(SourceKind::FilePicker, "first", "first")
            })
            .unwrap();
        let second = catalog
            .insert_track(NewTrack {
                source: TrackSource::new(
                    SourceId::new(SourceKind::FilePicker, "second"),
                    vec![shared.clone()],
                ),
                ..record(SourceKind::FilePicker, "second", "second")
            })
            .unwrap();

        assert_eq!(
            catalog.resolve_source_id(&shared),
            IdentityResolution::Ambiguous(vec![first, second])
        );
        assert_eq!(
            catalog.resolve_source_id(&SourceId::new(SourceKind::FilePicker, "first")),
            IdentityResolution::Resolved(first)
        );

        catalog.remove_track(first).unwrap();
        assert_eq!(
            catalog.resolve_source_id(&shared),
            IdentityResolution::Resolved(second)
        );
        catalog
            .update_track(
                second,
                NewTrack {
                    source: TrackSource::new(
                        SourceId::new(SourceKind::FilePicker, "second"),
                        vec![
                            SourceId::new(SourceKind::FilePicker, "alias-one"),
                            SourceId::new(SourceKind::FilePicker, "alias-two"),
                        ],
                    ),
                    ..record(SourceKind::FilePicker, "second", "updated")
                },
            )
            .unwrap();
        assert_eq!(
            catalog.resolve_source_id(&shared),
            IdentityResolution::NotFound
        );
        assert_eq!(
            catalog.resolve_source_id(&SourceId::new(SourceKind::FilePicker, "alias-one")),
            IdentityResolution::Resolved(second)
        );
    }

    #[test]
    fn aliases_do_not_reject_snapshots_but_duplicate_primaries_do() {
        let mut catalog = Catalog::default();
        let shared = SourceId::new(SourceKind::FilePicker, "/music/shared.mp3");
        let first = NewTrack {
            source: TrackSource::new(
                SourceId::new(SourceKind::FilePicker, "first"),
                vec![shared.clone()],
            ),
            ..record(SourceKind::FilePicker, "first", "first")
        };
        let second = NewTrack {
            source: TrackSource::new(
                SourceId::new(SourceKind::FilePicker, "second"),
                vec![shared],
            ),
            ..record(SourceKind::FilePicker, "second", "second")
        };
        let result = catalog.synchronize(vec![first.clone(), second]).unwrap();
        assert_eq!(result.inserted, 2);
        assert_eq!(
            catalog.resolve_source_id(&first.source.aliases[0]),
            IdentityResolution::Ambiguous(vec![TrackId(1), TrackId(2)])
        );

        let before = catalog.get_all_tracks();
        assert_eq!(
            catalog.synchronize(vec![
                record(SourceKind::FilePicker, "duplicate", "a"),
                record(SourceKind::FilePicker, "duplicate", "b"),
            ]),
            Err(CatalogError::DuplicateSource)
        );
        assert_eq!(catalog.get_all_tracks(), before);
    }

    #[test]
    fn primary_identity_wins_over_another_tracks_shared_alias() {
        let mut catalog = Catalog::default();
        let primary = SourceId::new(SourceKind::FilePicker, "exact-primary");
        let exact_track = catalog
            .insert_track(NewTrack {
                source: TrackSource::new(primary.clone(), Vec::new()),
                ..record(SourceKind::FilePicker, "exact-primary", "exact")
            })
            .unwrap();
        let other_track = catalog
            .insert_track(NewTrack {
                source: TrackSource::new(
                    SourceId::new(SourceKind::FilePicker, "other-primary"),
                    vec![primary.clone()],
                ),
                ..record(SourceKind::FilePicker, "other-primary", "other")
            })
            .unwrap();

        assert_ne!(exact_track, other_track);
        assert_eq!(
            catalog.resolve_source_id(&primary),
            IdentityResolution::Resolved(exact_track)
        );
    }

    #[test]
    fn updating_one_track_preserves_another_owner_of_a_shared_alias() {
        let mut catalog = Catalog::default();
        let shared = SourceId::new(SourceKind::FilePicker, "shared-alias");
        let first = catalog
            .insert_track(NewTrack {
                source: TrackSource::new(
                    SourceId::new(SourceKind::FilePicker, "first-primary"),
                    vec![shared.clone()],
                ),
                ..record(SourceKind::FilePicker, "first-primary", "first")
            })
            .unwrap();
        let second = catalog
            .insert_track(NewTrack {
                source: TrackSource::new(
                    SourceId::new(SourceKind::FilePicker, "second-primary"),
                    vec![shared.clone()],
                ),
                ..record(SourceKind::FilePicker, "second-primary", "second")
            })
            .unwrap();
        let replacement_alias = SourceId::new(SourceKind::FilePicker, "replacement-alias");

        catalog
            .update_track(
                first,
                NewTrack {
                    source: TrackSource::new(
                        SourceId::new(SourceKind::FilePicker, "first-primary"),
                        vec![replacement_alias.clone()],
                    ),
                    ..record(SourceKind::FilePicker, "first-primary", "updated")
                },
            )
            .unwrap();

        assert_eq!(
            catalog.resolve_source_id(&shared),
            IdentityResolution::Resolved(second)
        );
        assert_eq!(
            catalog.resolve_source_id(&replacement_alias),
            IdentityResolution::Resolved(first)
        );
    }

    #[test]
    fn identical_metadata_and_path_do_not_merge_distinct_primary_identities() {
        let mut catalog = Catalog::default();
        let metadata = TrackMetadata {
            title: "same title".into(),
            artist: "same artist".into(),
            album: "same album".into(),
            file_ref: "/same/path.mp3".into(),
            duration_ms: 1000,
            artwork_ref: None,
            track_number: 1,
            date_added_ms: None,
        };
        let first = catalog
            .insert_track(NewTrack {
                source: TrackSource::new(
                    SourceId::new(SourceKind::FilePicker, "primary-one"),
                    Vec::new(),
                ),
                metadata: metadata.clone(),
            })
            .unwrap();
        let second = catalog
            .insert_track(NewTrack {
                source: TrackSource::new(
                    SourceId::new(SourceKind::FilePicker, "primary-two"),
                    Vec::new(),
                ),
                metadata,
            })
            .unwrap();

        assert_ne!(first, second);
        assert_eq!(catalog.get_track_count(), 2);
    }

    #[test]
    fn revisioned_sync_is_strict_and_invalid_snapshots_do_not_consume_revision() {
        let mut catalog = Catalog::default();
        let first = record(SourceKind::FilePicker, "one", "revision one");
        let second = record(SourceKind::FilePicker, "two", "revision two");

        catalog.synchronize_at_revision(1, vec![first]).unwrap();
        catalog.synchronize_at_revision(2, vec![second]).unwrap();
        let revision_two_state = catalog.get_all_tracks();
        assert_eq!(revision_two_state[0].metadata.title, "revision two");

        assert_eq!(
            catalog
                .synchronize_at_revision(1, vec![record(SourceKind::FilePicker, "stale", "stale")]),
            Err(CatalogError::StaleRevision)
        );
        assert_eq!(
            catalog.synchronize_at_revision(
                2,
                vec![record(SourceKind::FilePicker, "duplicate", "duplicate")]
            ),
            Err(CatalogError::StaleRevision)
        );
        assert_eq!(
            catalog
                .synchronize_at_revision(3, vec![record(SourceKind::FilePicker, "", "invalid")],),
            Err(CatalogError::InvalidSource)
        );
        assert_eq!(catalog.last_sync_revision(), 2);
        assert_eq!(catalog.get_all_tracks(), revision_two_state);
        catalog
            .synchronize_at_revision(
                3,
                vec![record(SourceKind::FilePicker, "three", "revision three")],
            )
            .unwrap();
        assert_eq!(catalog.last_sync_revision(), 3);
        assert_eq!(catalog.get_all_tracks()[0].metadata.title, "revision three");
    }

    #[test]
    fn a_recreated_catalog_starts_revision_ordering_at_zero() {
        let mut catalog = Catalog::default();
        catalog
            .synchronize_at_revision(
                1,
                vec![record(SourceKind::FilePicker, "first-instance", "first")],
            )
            .unwrap();
        let recreated_catalog = Catalog::default();
        assert_eq!(recreated_catalog.last_sync_revision(), 0);
    }

    #[test]
    fn alias_owner_is_removed_when_last_owner_is_removed() {
        let mut catalog = Catalog::default();
        let alias = SourceId::new(SourceKind::FilePicker, "/music/only.mp3");
        let track = catalog
            .insert_track(NewTrack {
                source: TrackSource::new(
                    SourceId::new(SourceKind::FilePicker, "primary"),
                    vec![alias.clone()],
                ),
                ..record(SourceKind::FilePicker, "primary", "only")
            })
            .unwrap();
        catalog.remove_track(track).unwrap();
        assert_eq!(
            catalog.resolve_source_id(&alias),
            IdentityResolution::NotFound
        );
    }

    #[test]
    fn concurrent_catalog_operations_are_serializable() {
        let catalog = Arc::new(std::sync::Mutex::new(Catalog::default()));
        let start = Arc::new(Barrier::new(9));
        let workers = (0..8)
            .map(|index| {
                let catalog = Arc::clone(&catalog);
                let start = Arc::clone(&start);
                thread::spawn(move || {
                    start.wait();
                    catalog
                        .lock()
                        .unwrap()
                        .insert_track(record(
                            SourceKind::FilePicker,
                            &format!("picker-{index}"),
                            "same metadata is not identity",
                        ))
                        .unwrap()
                })
            })
            .collect::<Vec<_>>();
        start.wait();
        let ids = workers
            .into_iter()
            .map(|worker| worker.join().unwrap())
            .collect::<HashSet<_>>();
        assert_eq!(ids.len(), 8);
        assert_eq!(catalog.lock().unwrap().get_track_count(), 8);
    }
}
