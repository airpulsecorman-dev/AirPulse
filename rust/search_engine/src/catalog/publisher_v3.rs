use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use super::errors_v3::{CatalogV3Error, RevisionKind};
use super::identity_v3::{IdentityResolutionV3, SourceIdentity, TrackIdV3};
use super::models_v3::{CatalogSnapshotV3, TrackCandidateV3};
use super::snapshot_v3::{
    build_snapshot, canonical_content_matches, resolve_identity, validate_candidates,
};

#[derive(Debug)]
struct WriterState {
    next_track_id: u64,
}

#[derive(Debug)]
pub struct CatalogPublisherV3 {
    writer: Mutex<WriterState>,
    active: Mutex<Arc<CatalogSnapshotV3>>,
}

impl Default for CatalogPublisherV3 {
    fn default() -> Self {
        Self::new()
    }
}

impl CatalogPublisherV3 {
    pub fn new() -> Self {
        Self {
            writer: Mutex::new(WriterState { next_track_id: 0 }),
            active: Mutex::new(Arc::new(CatalogSnapshotV3 {
                sync_revision: 0,
                catalog_revision: 0,
                tracks: Box::default(),
                primary_index: HashMap::new(),
                alias_index: HashMap::new(),
            })),
        }
    }

    pub fn snapshot(&self) -> Result<Arc<CatalogSnapshotV3>, CatalogV3Error> {
        self.active
            .lock()
            .map(|snapshot| Arc::clone(&snapshot))
            .map_err(|_| CatalogV3Error::LockPoisoned)
    }

    pub fn resolve_identity(
        &self,
        identity: &SourceIdentity,
    ) -> Result<IdentityResolutionV3, CatalogV3Error> {
        let snapshot = self.snapshot()?;
        Ok(resolve_identity(&snapshot, identity))
    }

    pub fn synchronize(
        &self,
        sync_revision: u64,
        candidate: Vec<TrackCandidateV3>,
    ) -> Result<Arc<CatalogSnapshotV3>, CatalogV3Error> {
        let mut writer = self
            .writer
            .lock()
            .map_err(|_| CatalogV3Error::LockPoisoned)?;
        let current = self.snapshot()?;

        if current.sync_revision == u64::MAX {
            return Err(CatalogV3Error::RevisionOverflow(RevisionKind::Sync));
        }
        if sync_revision <= current.sync_revision {
            return Err(CatalogV3Error::StaleSyncRevision);
        }

        let candidate = validate_candidates(candidate)?;
        let content_changed = !canonical_content_matches(&current, &candidate);
        let catalog_revision = if content_changed {
            current
                .catalog_revision
                .checked_add(1)
                .ok_or(CatalogV3Error::RevisionOverflow(RevisionKind::Catalog))?
        } else {
            current.catalog_revision
        };

        let mut next_track_id = writer.next_track_id;
        let mut ids = Vec::with_capacity(candidate.len());
        for track in &candidate {
            let existing_id = current
                .primary_index
                .get(&track.primary_identity)
                .map(|index| current.tracks[*index].id);
            let id = match existing_id {
                Some(id) => id,
                None => {
                    next_track_id = next_track_id
                        .checked_add(1)
                        .ok_or(CatalogV3Error::TrackIdExhausted)?;
                    TrackIdV3::new(next_track_id)
                }
            };
            ids.push(id);
        }

        let next_snapshot = build_snapshot(sync_revision, catalog_revision, candidate, ids)?;
        let mut active = self
            .active
            .lock()
            .map_err(|_| CatalogV3Error::LockPoisoned)?;
        writer.next_track_id = next_track_id;
        *active = Arc::clone(&next_snapshot);
        Ok(next_snapshot)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog::{CatalogV3Error, SourceKind};
    use std::sync::{Barrier, RwLock};
    use std::thread;

    fn track(primary: &str, ordinal: u64, title: &str) -> TrackCandidateV3 {
        TrackCandidateV3 {
            primary_identity: SourceIdentity::new(SourceKind::FilePicker, primary),
            aliases: Vec::new(),
            ordinal,
            title: title.into(),
            artist: "artist".into(),
            album: "album".into(),
            search_title: title.to_lowercase(),
            search_artist: "artist".into(),
            search_album: "album".into(),
            file_ref: format!("/{primary}.mp3"),
            duration_ms: 1000,
            track_number: 0,
            artwork_ref: None,
            date_added_ms: None,
        }
    }

    #[test]
    fn starts_empty_and_accepts_sparse_increasing_sync_revisions() {
        let catalog = CatalogPublisherV3::new();
        let initial = catalog.snapshot().unwrap();
        assert_eq!(initial.sync_revision(), 0);
        assert_eq!(initial.catalog_revision(), 0);
        assert!(initial.tracks().is_empty());

        let published = catalog
            .synchronize(7, vec![track("one", 0, "One")])
            .unwrap();
        assert_eq!(published.sync_revision(), 7);
        assert_eq!(published.catalog_revision(), 1);
        assert!(matches!(
            catalog.synchronize(7, Vec::new()),
            Err(CatalogV3Error::StaleSyncRevision)
        ));
        assert!(matches!(
            catalog.synchronize(6, Vec::new()),
            Err(CatalogV3Error::StaleSyncRevision)
        ));
        assert_eq!(catalog.snapshot().unwrap().sync_revision(), 7);
    }

    #[test]
    fn identical_content_advances_sync_revision_but_not_catalog_revision() {
        let catalog = CatalogPublisherV3::new();
        let first = track("one", 0, "One");
        let published = catalog.synchronize(1, vec![first.clone()]).unwrap();
        let same = catalog.synchronize(4, vec![first]).unwrap();
        assert_eq!(same.sync_revision(), 4);
        assert_eq!(same.catalog_revision(), 1);
        assert_eq!(same.tracks()[0].id(), published.tracks()[0].id());
        assert!(!Arc::ptr_eq(&same, &published));
    }

    #[test]
    fn ordinals_are_sorted_unique_consecutive_and_start_at_zero() {
        let catalog = CatalogPublisherV3::new();
        let snapshot = catalog
            .synchronize(
                1,
                vec![
                    track("third", 2, "Third"),
                    track("first", 0, "First"),
                    track("second", 1, "Second"),
                ],
            )
            .unwrap();
        assert_eq!(
            snapshot
                .tracks()
                .iter()
                .map(|track| track.title())
                .collect::<Vec<_>>(),
            vec!["First", "Second", "Third"]
        );
        assert_eq!(
            snapshot
                .tracks()
                .iter()
                .map(|track| track.ordinal())
                .collect::<Vec<_>>(),
            vec![0, 1, 2]
        );
        assert_eq!(snapshot.tracks()[0].id().get(), 1);
        assert_eq!(snapshot.tracks()[1].id().get(), 2);
        assert_eq!(snapshot.tracks()[2].id().get(), 3);

        for invalid_ordinals in [[0, 1, 1], [0, 1, 3], [1, 2, 3]] {
            let invalid = invalid_ordinals
                .into_iter()
                .enumerate()
                .map(|(index, ordinal)| {
                    track(&format!("invalid-{index}"), ordinal, "Invalid ordinal")
                })
                .collect();
            assert!(matches!(
                CatalogPublisherV3::new().synchronize(1, invalid),
                Err(CatalogV3Error::InvalidOrdinal)
            ));
        }
    }

    #[test]
    fn source_indices_support_shared_ambiguous_aliases_and_primary_precedence() {
        let shared = SourceIdentity::new(SourceKind::FilePicker, "shared");
        let mut first = track("first", 0, "First");
        first.aliases.push(shared.clone());
        let mut second = track("second", 1, "Second");
        second.aliases.push(shared.clone());

        let alias_only_catalog = CatalogPublisherV3::new();
        let alias_only = alias_only_catalog
            .synchronize(1, vec![first.clone(), second.clone()])
            .unwrap();
        assert_eq!(
            alias_only_catalog.resolve_identity(&shared).unwrap(),
            IdentityResolutionV3::Ambiguous(vec![
                alias_only.tracks()[0].id(),
                alias_only.tracks()[1].id()
            ])
        );

        let exact_catalog = CatalogPublisherV3::new();
        let exact = track("shared", 2, "Exact primary");
        let snapshot = exact_catalog
            .synchronize(1, vec![first, second, exact])
            .unwrap();
        assert_eq!(
            exact_catalog.resolve_identity(&shared).unwrap(),
            IdentityResolutionV3::Resolved(snapshot.tracks()[2].id())
        );
        assert_eq!(
            exact_catalog
                .resolve_identity(&SourceIdentity::new(SourceKind::FilePicker, "missing"))
                .unwrap(),
            IdentityResolutionV3::NotFound
        );
    }

    #[test]
    fn invalid_identity_alias_and_primary_duplicates_reject_whole_candidate() {
        let catalog = CatalogPublisherV3::new();
        let before = catalog.snapshot().unwrap();

        assert!(matches!(
            catalog.synchronize(1, vec![track("", 0, "Empty identity")]),
            Err(CatalogV3Error::EmptySourceIdentity)
        ));
        let duplicate_primary = vec![track("same", 0, "First"), track("same", 1, "Second")];
        assert!(matches!(
            catalog.synchronize(1, duplicate_primary),
            Err(CatalogV3Error::DuplicatePrimaryIdentity)
        ));
        let mut duplicate_aliases = track("primary", 0, "Duplicate aliases");
        let alias = SourceIdentity::new(SourceKind::FilePicker, "alias");
        duplicate_aliases.aliases = vec![alias.clone(), alias];
        assert!(matches!(
            catalog.synchronize(1, vec![duplicate_aliases]),
            Err(CatalogV3Error::DuplicateAliasIdentity)
        ));
        assert!(Arc::ptr_eq(&before, &catalog.snapshot().unwrap()));
        assert_eq!(catalog.snapshot().unwrap().sync_revision(), 0);
    }

    #[test]
    fn alias_order_is_not_canonical_but_alias_changes_are() {
        let catalog = CatalogPublisherV3::new();
        let mut original = track("primary", 0, "Title");
        original.aliases = vec![
            SourceIdentity::new(SourceKind::FilePicker, "z"),
            SourceIdentity::new(SourceKind::FilePicker, "a"),
        ];
        let first = catalog.synchronize(1, vec![original.clone()]).unwrap();

        original.aliases.reverse();
        let same = catalog.synchronize(2, vec![original.clone()]).unwrap();
        assert_eq!(same.catalog_revision(), first.catalog_revision());
        assert_eq!(same.tracks()[0].id(), first.tracks()[0].id());

        original.aliases.pop();
        let changed = catalog.synchronize(3, vec![original]).unwrap();
        assert_eq!(changed.catalog_revision(), first.catalog_revision() + 1);
    }

    #[test]
    fn ids_follow_primary_identity_and_removed_ids_are_not_reused() {
        let catalog = CatalogPublisherV3::new();
        let original = catalog.synchronize(1, vec![track("old", 0, "A")]).unwrap();
        let original_id = original.tracks()[0].id();
        let same_identity = catalog
            .synchronize(2, vec![track("old", 0, "Changed")])
            .unwrap();
        assert_eq!(same_identity.tracks()[0].id(), original_id);

        let changed_identity = catalog
            .synchronize(3, vec![track("new", 0, "Changed")])
            .unwrap();
        let changed_id = changed_identity.tracks()[0].id();
        assert_ne!(changed_id, original_id);
        catalog.synchronize(4, Vec::new()).unwrap();
        let reintroduced = catalog.synchronize(5, vec![track("old", 0, "A")]).unwrap();
        assert_ne!(reintroduced.tracks()[0].id(), original_id);
        assert_ne!(reintroduced.tracks()[0].id(), changed_id);
    }

    #[test]
    fn rejected_candidate_does_not_publish_or_consume_an_id() {
        let catalog = CatalogPublisherV3::new();
        let first = catalog
            .synchronize(1, vec![track("first", 0, "First")])
            .unwrap();
        let before = catalog.snapshot().unwrap();
        let mut invalid = track("invalid", 0, "Invalid");
        invalid.duration_ms = -1;
        assert!(matches!(
            catalog.synchronize(2, vec![invalid]),
            Err(CatalogV3Error::InvalidMetadata)
        ));
        assert!(Arc::ptr_eq(&before, &catalog.snapshot().unwrap()));
        assert_eq!(catalog.snapshot().unwrap().sync_revision(), 1);

        let next = catalog
            .synchronize(2, vec![track("second", 0, "Second")])
            .unwrap();
        assert_eq!(
            next.tracks()[0].id().get(),
            first.tracks()[0].id().get() + 1
        );
    }

    #[test]
    fn partially_assigned_ids_are_not_consumed_when_a_later_id_overflows() {
        let catalog = CatalogPublisherV3::new();
        catalog
            .synchronize(1, vec![track("existing", 0, "Existing")])
            .unwrap();
        catalog.writer.lock().unwrap().next_track_id = u64::MAX - 1;
        let before = catalog.snapshot().unwrap();
        assert!(matches!(
            catalog.synchronize(
                2,
                vec![
                    track("existing", 0, "Existing"),
                    track("new-one", 1, "New one"),
                    track("new-two", 2, "New two"),
                ],
            ),
            Err(CatalogV3Error::TrackIdExhausted)
        ));
        assert!(Arc::ptr_eq(&before, &catalog.snapshot().unwrap()));
        assert_eq!(catalog.writer.lock().unwrap().next_track_id, u64::MAX - 1);

        let succeeds = catalog
            .synchronize(
                2,
                vec![
                    track("existing", 0, "Existing"),
                    track("new-one", 1, "New one"),
                ],
            )
            .unwrap();
        assert_eq!(succeeds.tracks()[1].id().get(), u64::MAX);
    }

    #[test]
    fn canonical_changes_increment_revision_and_old_snapshots_remain_readable() {
        let catalog = CatalogPublisherV3::new();
        let first = catalog
            .synchronize(1, vec![track("first", 0, "First")])
            .unwrap();
        let second = catalog
            .synchronize(2, vec![track("first", 0, "Updated")])
            .unwrap();
        assert_eq!(first.catalog_revision(), 1);
        assert_eq!(second.catalog_revision(), 2);
        assert_eq!(first.tracks()[0].title(), "First");
        assert_eq!(second.tracks()[0].title(), "Updated");
    }

    #[test]
    fn ordinal_changes_increment_catalog_revision() {
        let catalog = CatalogPublisherV3::new();
        let initial = catalog
            .synchronize(
                1,
                vec![track("first", 0, "First"), track("second", 1, "Second")],
            )
            .unwrap();
        let reordered = catalog
            .synchronize(
                2,
                vec![track("second", 0, "Second"), track("first", 1, "First")],
            )
            .unwrap();
        assert_eq!(reordered.catalog_revision(), initial.catalog_revision() + 1);
        assert_ne!(reordered.tracks()[0].id(), initial.tracks()[0].id());
    }

    #[test]
    fn revision_and_id_overflows_are_typed_and_non_mutating() {
        let catalog = CatalogPublisherV3::new();
        catalog
            .synchronize(1, vec![track("one", 0, "One")])
            .unwrap();
        {
            let mut active = catalog.active.lock().unwrap();
            Arc::make_mut(&mut active).catalog_revision = u64::MAX;
        }
        let before = catalog.snapshot().unwrap();
        assert!(matches!(
            catalog.synchronize(2, vec![track("two", 0, "Two")]),
            Err(CatalogV3Error::RevisionOverflow(RevisionKind::Catalog))
        ));
        assert!(Arc::ptr_eq(&before, &catalog.snapshot().unwrap()));
        assert_eq!(before.tracks()[0].id().get(), 1);

        {
            let mut active = catalog.active.lock().unwrap();
            Arc::make_mut(&mut active).sync_revision = u64::MAX;
        }
        assert!(matches!(
            catalog.synchronize(u64::MAX, Vec::new()),
            Err(CatalogV3Error::RevisionOverflow(RevisionKind::Sync))
        ));
    }

    #[test]
    fn concurrent_readers_only_observe_complete_snapshots() {
        let catalog = Arc::new(CatalogPublisherV3::new());
        catalog
            .synchronize(1, vec![track("first", 0, "First")])
            .unwrap();
        let start = Arc::new(Barrier::new(5));
        let observed = Arc::new(RwLock::new(Vec::new()));
        let readers = (0..4)
            .map(|_| {
                let catalog = Arc::clone(&catalog);
                let start = Arc::clone(&start);
                let observed = Arc::clone(&observed);
                thread::spawn(move || {
                    start.wait();
                    for _ in 0..100 {
                        let snapshot = catalog.snapshot().unwrap();
                        assert_eq!(snapshot.track_count(), 1);
                        assert_eq!(snapshot.tracks()[0].ordinal(), 0);
                        assert_eq!(snapshot.tracks()[0].primary_identity().value(), "first");
                        observed.write().unwrap().push(snapshot.sync_revision());
                    }
                })
            })
            .collect::<Vec<_>>();
        start.wait();
        for revision in 2..20 {
            catalog
                .synchronize(
                    revision,
                    vec![track("first", 0, &format!("Title {revision}"))],
                )
                .unwrap();
        }
        for reader in readers {
            reader.join().unwrap();
        }
        assert_eq!(observed.read().unwrap().len(), 400);
        assert_eq!(catalog.snapshot().unwrap().sync_revision(), 19);
    }
}
