enum CatalogSourceKind {
  androidMediaStore(1),
  macOSFile(2),
  filePicker(3),
  other(4);

  const CatalogSourceKind(this.nativeValue);

  final int nativeValue;

  static CatalogSourceKind fromNativeValue(int value) => switch (value) {
    1 => CatalogSourceKind.androidMediaStore,
    2 => CatalogSourceKind.macOSFile,
    3 => CatalogSourceKind.filePicker,
    4 => CatalogSourceKind.other,
    _ => throw FormatException('Unknown Rust catalog source kind: $value'),
  };
}

class CatalogSourceId {
  const CatalogSourceId({required this.kind, required this.value});

  final CatalogSourceKind kind;
  final String value;

  @override
  bool operator ==(Object other) =>
      other is CatalogSourceId && other.kind == kind && other.value == value;

  @override
  int get hashCode => Object.hash(kind, value);
}

class CatalogTrack {
  CatalogTrack({
    required this.sourceId,
    required List<CatalogSourceId> aliases,
    required this.title,
    required this.artist,
    required this.album,
    required this.fileReference,
    required this.durationMilliseconds,
    required this.trackNumber,
    this.artworkReference,
    this.dateAdded,
  }) : aliases = List.unmodifiable(aliases);

  final CatalogSourceId sourceId;
  final List<CatalogSourceId> aliases;
  final String title;
  final String artist;
  final String album;
  final String fileReference;
  final int durationMilliseconds;
  final int trackNumber;
  final String? artworkReference;
  final DateTime? dateAdded;
}

class CatalogTrackEntry {
  const CatalogTrackEntry({required this.trackId, required this.track});

  final int trackId;
  final CatalogTrack track;
}

class CatalogSyncResult {
  const CatalogSyncResult({
    required this.inserted,
    required this.updated,
    required this.removed,
  });

  final int inserted;
  final int updated;
  final int removed;
}

abstract interface class LibraryCatalogShadowEngine {
  Future<void> initializeCatalog();
  Future<int> insertCatalogTrack(CatalogTrack track);
  Future<void> updateCatalogTrack(int trackId, CatalogTrack track);
  Future<void> removeCatalogTrack(int trackId);
  Future<CatalogTrackEntry> getCatalogTrack(int trackId);
  Future<CatalogTrackEntry?> getCatalogTrackBySource(CatalogSourceId sourceId);
  Future<List<CatalogTrackEntry>> getAllCatalogTracks();
  Future<int> getCatalogTrackCount();
  Future<void> clearCatalog();
  Future<CatalogSyncResult> synchronizeCatalog(List<CatalogTrack> tracks);
}
