use std::collections::{BTreeMap, HashMap, HashSet};

use super::errors::CatalogError;
use super::identity::{SourceId, TrackId};
use super::models::{CatalogSyncResult, NewTrack, Track};

#[derive(Debug, Default)]
pub struct Catalog {
    tracks: BTreeMap<TrackId, Track>,
    source_ids: HashMap<SourceId, TrackId>,
    next_track_id: u64,
}

impl Catalog {
    pub fn insert_track(&mut self, new_track: NewTrack) -> Result<TrackId, CatalogError> {
        let identities = validate_source(&new_track)?;
        if self.source_ids.contains_key(&new_track.source.primary) {
            return Err(CatalogError::AlreadyExists);
        }
        if identities
            .iter()
            .skip(1)
            .any(|id| self.source_ids.contains_key(id))
        {
            return Err(CatalogError::DuplicateSource);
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
        if identities.iter().any(|source_id| {
            self.source_ids
                .get(source_id)
                .is_some_and(|owner| *owner != id)
        }) {
            return Err(CatalogError::DuplicateSource);
        }
        let previous = current.source.identities().cloned().collect::<Vec<_>>();
        for source_id in previous {
            self.source_ids.remove(&source_id);
        }
        for source_id in identities {
            self.source_ids.insert(source_id, id);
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
        for source_id in track.source.identities() {
            self.source_ids.remove(source_id);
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
        self.source_ids.clear();
    }

    pub fn resolve_source_id(&self, id: &SourceId) -> Option<TrackId> {
        self.source_ids.get(id).copied()
    }

    pub fn synchronize(
        &mut self,
        records: Vec<NewTrack>,
    ) -> Result<CatalogSyncResult, CatalogError> {
        let mut unique_source_ids = HashSet::new();
        let mut prepared = Vec::with_capacity(records.len());
        for record in records {
            let identities = validate_source(&record)?;
            if identities
                .iter()
                .any(|source_id| !unique_source_ids.insert(source_id.clone()))
            {
                return Err(CatalogError::DuplicateSource);
            }
            prepared.push((record, identities));
        }

        let mut next_track_id = self.next_track_id;
        let mut used_ids = HashSet::new();
        let mut tracks = BTreeMap::new();
        let mut source_ids = HashMap::new();
        let mut result = CatalogSyncResult::default();

        for (record, identities) in prepared {
            let existing_id = self
                .source_ids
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
            for source_id in identities {
                source_ids.insert(source_id, id);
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
        self.source_ids = source_ids;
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
        for source_id in track.source.identities() {
            self.source_ids.insert(source_id.clone(), track.id);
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
    use crate::catalog::{SourceId, SourceKind, TrackMetadata, TrackSource};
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
            Some(android_id)
        );
        assert_eq!(
            catalog.resolve_source_id(&SourceId::new(SourceKind::FilePicker, "picker-id")),
            Some(android_id)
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
