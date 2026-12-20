import 'dart:async';
import 'dart:ffi';

import 'package:airpulse/domain/entities/album.dart';
import 'package:airpulse/domain/entities/artist.dart';
import 'package:airpulse/domain/entities/playlist.dart';
import 'package:airpulse/domain/entities/song.dart';
import 'package:airpulse/domain/entities/song_deletion_result.dart';
import 'package:airpulse/presentation/providers/library_provider.dart';
import 'package:airpulse/services/library_search_ffi.dart';
import 'package:airpulse/services/library_catalog_shadow.dart';
import 'package:airpulse/services/library_search_service.dart';
import 'package:airpulse/services/library_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

const _rustLibraryPath = String.fromEnvironment('AIRPULSE_RUST_LIBRARY');

Song _song(
  String id, {
  String title = '',
  String artist = '',
  String album = '',
}) => Song(
  id: id,
  title: title,
  artist: artist,
  album: album,
  filePath: '/music/$id.mp3',
  duration: Duration.zero,
);

CatalogTrack _catalogTrack(
  CatalogSourceKind kind,
  String sourceId, {
  String title = 'Catalog title',
  List<CatalogSourceId> aliases = const [],
}) => CatalogTrack(
  sourceId: CatalogSourceId(kind: kind, value: sourceId),
  aliases: aliases,
  title: title,
  artist: 'Catalog artist',
  album: 'Catalog album',
  fileReference: '/catalog/$sourceId.mp3',
  durationMilliseconds: 1234,
  trackNumber: 7,
  artworkReference: '/artwork/$sourceId.jpg',
  dateAdded: DateTime.utc(2025, 1, 2),
);

class _RecordingCatalogEngine extends LibrarySearchEngine
    implements LibraryCatalogShadowEngine {
  int initializeCatalogCount = 0;
  int activeSynchronizations = 0;
  int maxActiveSynchronizations = 0;
  final List<List<CatalogTrack>> synchronizedTracks = [];
  final List<int> synchronizedRevisions = [];
  final List<Completer<CatalogSyncResult>> synchronizationCompletions = [];

  @override
  Future<void> initialize() async {}

  @override
  Future<void> updateIndex(List<Song> songs) async {}

  @override
  Future<List<String>> searchIds(String query) async => const [];

  @override
  Future<void> close() async {}

  @override
  Future<void> initializeCatalog() async {
    initializeCatalogCount++;
  }

  @override
  Future<int> insertCatalogTrack(CatalogTrack track) async => 1;

  @override
  Future<void> updateCatalogTrack(int trackId, CatalogTrack track) async {}

  @override
  Future<void> removeCatalogTrack(int trackId) async {}

  @override
  Future<CatalogTrackEntry> getCatalogTrack(int trackId) async =>
      CatalogTrackEntry(
        trackId: trackId,
        track: _catalogTrack(CatalogSourceKind.other, '$trackId'),
      );

  @override
  Future<CatalogTrackEntry?> getCatalogTrackBySource(
    CatalogSourceId sourceId,
  ) async => null;

  @override
  Future<List<CatalogTrackEntry>> getAllCatalogTracks() async => const [];

  @override
  Future<int> getCatalogTrackCount() async => synchronizedTracks.length;

  @override
  Future<void> clearCatalog() async {}

  @override
  Future<CatalogSyncOutcome> synchronizeCatalog(
    int revision,
    List<CatalogTrack> tracks,
  ) {
    synchronizedTracks.add(List<CatalogTrack>.of(tracks));
    synchronizedRevisions.add(revision);
    activeSynchronizations++;
    if (activeSynchronizations > maxActiveSynchronizations) {
      maxActiveSynchronizations = activeSynchronizations;
    }
    final completer = Completer<CatalogSyncResult>();
    synchronizationCompletions.add(completer);
    completer.future.then<void>(
      (_) => activeSynchronizations--,
      onError: (Object _, StackTrace __) => activeSynchronizations--,
    );
    return completer.future;
  }
}

class _RecordingEngine extends LibrarySearchEngine {
  int initializeCount = 0;
  int closeCount = 0;
  int updateCount = 0;
  int searchCount = 0;
  bool failInitialize = false;
  bool failUpdate = false;
  bool failSearch = false;
  List<Song> indexedSongs = const [];
  final List<String> searchedQueries = [];
  final Map<String, Completer<List<String>>> pendingSearches = {};
  Completer<void>? nextSearch;

  @override
  Future<void> initialize() async {
    initializeCount++;
    if (failInitialize) throw StateError('injected initialize failure');
  }

  @override
  Future<void> updateIndex(List<Song> songs) async {
    updateCount++;
    if (failUpdate) throw StateError('injected index update failure');
    indexedSongs = List<Song>.of(songs);
  }

  @override
  Future<List<String>> searchIds(String query) async {
    searchCount++;
    searchedQueries.add(query);
    if (nextSearch != null && !nextSearch!.isCompleted) {
      nextSearch!.complete();
    }
    if (failSearch) throw StateError('injected search failure');
    final pendingSearch = pendingSearches.remove(query);
    if (pendingSearch != null) return pendingSearch.future;
    final normalizedQuery = query.toLowerCase();
    return indexedSongs
        .where(
          (song) =>
              normalizedQuery.isEmpty ||
              song.title.toLowerCase().contains(normalizedQuery) ||
              song.artist.toLowerCase().contains(normalizedQuery) ||
              song.album.toLowerCase().contains(normalizedQuery),
        )
        .map((song) => song.id)
        .toList();
  }

  @override
  Future<void> close() async {
    closeCount++;
  }
}

class _TestLibraryService extends LibraryService {
  _TestLibraryService(this.songs);

  List<Song> songs;
  Object? deletionError;
  SongDeletionResult Function(List<Song> songs)? deletionResult;

  @override
  Future<bool> requestPermissions() async => true;

  @override
  Future<List<Song>> getAllSongs() async => songs;

  @override
  Future<List<Album>> getAllAlbums([List<Song>? songs]) async => const [];

  @override
  Future<List<Artist>> getAllArtists([List<Song>? songs]) async => const [];

  @override
  Future<List<Playlist>> getAllPlaylists() async => const [];

  @override
  Future<SongDeletionResult> deleteSongsFromDevice(List<Song> songs) async {
    final error = deletionError;
    if (error != null) throw error;
    return deletionResult?.call(songs) ??
        SongDeletionResult(
          status: SongDeletionStatus.completed,
          deletedSongIds: songs.map((song) => song.id).toSet(),
        );
  }
}

class _ControlledLibraryService extends _TestLibraryService {
  _ControlledLibraryService() : super(const []);

  final List<Completer<List<Song>>> fetches = [];

  @override
  Future<List<Song>> getAllSongs() {
    final fetch = Completer<List<Song>>();
    fetches.add(fetch);
    return fetch.future;
  }
}

Future<void> _waitFor(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Condition was not met before the deadline.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

Future<void> _waitForAsync(Future<bool> Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (!await condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException(
        'Async condition was not met before the deadline.',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

void main() {
  group('Dart library search fallback', () {
    test(
      'catalog snapshots coalesce to one active and one newest pending',
      () async {
        final engine = _RecordingCatalogEngine();
        final service = LibrarySearchService(nativeEngine: engine);
        await service.initialize();

        final first = _catalogTrack(CatalogSourceKind.filePicker, 'first');
        final second = _catalogTrack(CatalogSourceKind.filePicker, 'second');
        final third = _catalogTrack(CatalogSourceKind.filePicker, 'third');

        final firstFuture = service.synchronizeShadowCatalog([first]);
        await _waitFor(() => engine.synchronizedTracks.length == 1);
        final secondFuture = service.synchronizeShadowCatalog([second]);
        final secondExpectation = expectLater(
          secondFuture,
          throwsA(isA<StateError>()),
        );
        final thirdFuture = service.synchronizeShadowCatalog([third]);
        await _waitFor(() => engine.activeSynchronizations == 1);
        expect(engine.maxActiveSynchronizations, 1);
        expect(engine.synchronizedRevisions, [1]);

        engine.synchronizationCompletions.first.complete(
          const CatalogSyncResult(inserted: 1, updated: 0, removed: 0),
        );
        await firstFuture;
        await secondExpectation;
        await _waitFor(() => engine.synchronizedTracks.length == 2);
        expect(engine.synchronizedTracks.last.single.sourceId.value, 'third');
        expect(engine.synchronizedRevisions, [1, 3]);

        engine.synchronizationCompletions.last.complete(
          const CatalogSyncResult(inserted: 0, updated: 1, removed: 0),
        );
        final thirdResult = await thirdFuture;
        expect(thirdResult, isA<CatalogSyncResult>());
        expect((thirdResult as CatalogSyncResult).updated, 1);
        expect(engine.activeSynchronizations, 0);
        await service.close();
      },
    );

    test(
      'continues with the pending snapshot after an active failure',
      () async {
        final engine = _RecordingCatalogEngine();
        final service = LibrarySearchService(nativeEngine: engine);
        await service.initialize();

        final active = service.synchronizeShadowCatalog([
          _catalogTrack(CatalogSourceKind.filePicker, 'active'),
        ]);
        await _waitFor(() => engine.synchronizationCompletions.length == 1);
        final activeExpectation = expectLater(
          active,
          throwsA(isA<StateError>()),
        );
        final pending = service.synchronizeShadowCatalog([
          _catalogTrack(CatalogSourceKind.filePicker, 'pending'),
        ]);
        final pendingExpectation = expectLater(
          pending,
          throwsA(isA<StateError>()),
        );

        engine.synchronizationCompletions.first.completeError(
          StateError('injected active snapshot failure'),
        );
        await activeExpectation;
        await _waitFor(() => engine.synchronizationCompletions.length == 2);
        engine.synchronizationCompletions.last.completeError(
          StateError('injected pending snapshot failure'),
        );
        await pendingExpectation;
        expect(engine.synchronizedRevisions, [1, 2]);
        await service.close();
      },
    );

    test(
      'close completes active work and rejects the pending snapshot',
      () async {
        final engine = _RecordingCatalogEngine();
        final service = LibrarySearchService(nativeEngine: engine);
        await service.initialize();

        final active = service.synchronizeShadowCatalog([
          _catalogTrack(CatalogSourceKind.filePicker, 'active-close'),
        ]);
        await _waitFor(() => engine.synchronizationCompletions.length == 1);
        final pending = service.synchronizeShadowCatalog([
          _catalogTrack(CatalogSourceKind.filePicker, 'pending-close'),
        ]);
        final pendingExpectation = expectLater(
          pending,
          throwsA(isA<StateError>()),
        );
        final close = service.close();
        final afterClose = expectLater(
          service.synchronizeShadowCatalog([
            _catalogTrack(CatalogSourceKind.filePicker, 'after-close'),
          ]),
          throwsA(isA<StateError>()),
        );

        engine.synchronizationCompletions.first.complete(
          const CatalogSyncResult(inserted: 1, updated: 0, removed: 0),
        );
        expect(await active, isA<CatalogSyncResult>());
        await close.timeout(const Duration(seconds: 2));
        await pendingExpectation;
        await afterClose;
        expect(engine.synchronizedTracks, hasLength(1));
      },
    );

    test(
      'matches title, artist, and album with legacy lowercase semantics',
      () async {
        final engine = DartLibrarySearchEngine();
        final songs = [
          _song('title', title: 'CAFÉ del MAR'),
          _song('artist', artist: 'Álvaro'),
          _song('album', album: '東京 Nights'),
        ];

        await engine.initialize();
        await engine.updateIndex(songs);

        expect(await engine.searchIds('café'), ['title']);
        expect(await engine.searchIds('álvaro'), ['artist']);
        expect(await engine.searchIds('東京'), ['album']);
        expect(await engine.searchIds('cafe'), isEmpty);
        expect(await engine.searchIds(''), ['title', 'artist', 'album']);
        await engine.close();
      },
    );
  });

  group('LibrarySearchService', () {
    test(
      'initializes once and keeps its index for successive searches',
      () async {
        final native = _RecordingEngine();
        final service = LibrarySearchService(nativeEngine: native);
        final songs = [
          _song('one', title: 'Blue Sky'),
          _song('two', artist: 'Blue North'),
        ];

        await service.initialize();
        await service.initialize();
        await service.updateIndex(songs);

        expect(native.initializeCount, 1);
        expect(native.updateCount, 1);
        expect(await service.searchIds('sky'), ['one']);
        expect(await service.searchIds('blue'), ['one', 'two']);
        expect(native.updateCount, 1);

        await service.close();
        expect(native.closeCount, 1);
        await service.close();
        expect(native.closeCount, 1);
      },
    );

    test('updates the index when the library changes', () async {
      final native = _RecordingEngine();
      final service = LibrarySearchService(nativeEngine: native);
      await service.updateIndex([_song('old', title: 'First')]);
      expect(await service.searchIds('first'), ['old']);

      await service.updateIndex([_song('new', title: 'Second')]);
      expect(await service.searchIds('first'), isEmpty);
      expect(await service.searchIds('second'), ['new']);
      expect(native.updateCount, 2);
      await service.close();
    });

    test(
      'falls back to Dart and reports native initialization errors',
      () async {
        final native = _RecordingEngine()..failInitialize = true;
        final fallback = DartLibrarySearchEngine();
        final service = LibrarySearchService(
          nativeEngine: native,
          fallbackEngine: fallback,
        );

        await service.updateIndex([_song('one', title: 'First')]);

        expect(await service.searchIds('first'), ['one']);
        expect(native.initializeCount, 1);
        await service.close();
      },
    );

    test('falls back after native update and search failures', () async {
      final native = _RecordingEngine()..failUpdate = true;
      final service = LibrarySearchService(
        nativeEngine: native,
        fallbackEngine: DartLibrarySearchEngine(),
      );
      final songs = [_song('one', album: 'Fallback Album')];

      await service.updateIndex(songs);
      expect(await service.searchIds('fallback'), ['one']);

      await service.close();

      final failingSearch = _RecordingEngine()..failSearch = true;
      final searchFallback = LibrarySearchService(
        nativeEngine: failingSearch,
        fallbackEngine: DartLibrarySearchEngine(),
      );
      await searchFallback.updateIndex(songs);
      expect(await searchFallback.searchIds('album'), ['one']);
      expect(await searchFallback.searchIds('fallback'), ['one']);
      expect(failingSearch.initializeCount, 1);
      expect(failingSearch.searchedQueries, ['album']);
      await searchFallback.close();
    });

    test('surfaces calls made after close', () async {
      final service = LibrarySearchService();
      await service.initialize();
      await service.close();

      await expectLater(service.searchIds('query'), throwsA(isA<StateError>()));
    });

    test(
      'uses the Dart fallback if the FFI library cannot be opened',
      () async {
        final service = LibrarySearchService(
          nativeEngine: FfiLibrarySearchEngine(
            libraryPath: '/invalid/airpulse_search_library',
          ),
        );

        await service.updateIndex([_song('one', title: 'Recovered')]);
        expect(await service.searchIds('recovered'), ['one']);
        await service.close();
      },
    );
  });

  test(
    'LibraryProvider indexes loaded songs without changing search results',
    () async {
      final songs = [
        _song('one', title: 'Café Song'),
        _song('two', artist: 'Café Artist'),
        _song('three', album: 'Night'),
      ];
      final engine = _RecordingEngine();
      final searchService = LibrarySearchService(nativeEngine: engine);
      final provider = LibraryProvider(
        _TestLibraryService(songs),
        searchService: searchService,
      );

      await provider.loadLibrary();
      await _waitFor(() => engine.updateCount > 0);
      expect(engine.indexedSongs, songs);

      final searchCompleted = Completer<void>();
      engine.nextSearch = searchCompleted;
      provider.setSearchQuery('CAFÉ');
      expect(provider.songs, isEmpty);
      await searchCompleted.future.timeout(const Duration(seconds: 2));
      await _waitFor(() => provider.songs.length == 2);
      expect(provider.songs, [songs[0], songs[1]]);

      provider.setSearchQuery('');
      expect(provider.songs, songs);
      provider.dispose();
      await Future<void>.delayed(Duration.zero);
    },
  );

  test(
    'LibraryProvider resynchronizes the index after a reload and deletion',
    () async {
      final oldSong = _song('old', title: 'Old Library');
      final library = _TestLibraryService([oldSong]);
      final engine = _RecordingEngine();
      final searchService = LibrarySearchService(nativeEngine: engine);
      final provider = LibraryProvider(library, searchService: searchService);

      await provider.loadLibrary();
      await _waitFor(() => engine.updateCount > 0);
      expect(engine.indexedSongs, [oldSong]);

      final newSong = _song('new', title: 'New Library');
      library.songs = [newSong];
      await provider.loadLibrary();
      await _waitFor(() => engine.updateCount >= 2);
      expect(engine.indexedSongs, [newSong]);

      await provider.deleteSongs([newSong.id]);
      await _waitFor(() => engine.updateCount >= 3);
      expect(engine.indexedSongs, isEmpty);
      provider.setSearchQuery('second');
      await _waitFor(() => engine.searchedQueries.contains('second'));
      expect(provider.songs, isEmpty);

      provider.dispose();
      await Future<void>.delayed(Duration.zero);
    },
  );

  test(
    'LibraryProvider preserves a file-picker addition across an older load',
    () async {
      final oldSong = _song('old', title: 'Old Library');
      final addedSong = _song('added', title: 'Added Marker');
      final library = _ControlledLibraryService();
      final engine = _RecordingEngine();
      final provider = LibraryProvider(
        library,
        searchService: LibrarySearchService(nativeEngine: engine),
      );

      final load = provider.loadLibrary();
      await _waitFor(() => library.fetches.length == 1);
      provider.addSongsToCatalog([addedSong]);
      await _waitFor(() => engine.indexedSongs.contains(addedSong));

      library.fetches[0].complete([oldSong]);
      await _waitFor(() => library.fetches.length == 2);
      library.fetches[1].complete([oldSong]);
      await load;
      await _waitFor(
        () =>
            engine.indexedSongs.length == 2 &&
            engine.indexedSongs.contains(addedSong),
      );

      expect(provider.songs, [oldSong, addedSong]);
      expect(engine.indexedSongs, [oldSong, addedSong]);

      provider.setSearchQuery('added marker');
      await _waitFor(() => provider.songs.length == 1);
      expect(provider.songs.single, addedSong);
      provider.dispose();
      await Future<void>.delayed(Duration.zero);
    },
  );

  test(
    'LibraryProvider removes only IDs confirmed by a partial deletion',
    () async {
      final songs = [
        _song('first', title: 'First Marker'),
        _song('second', title: 'Second Marker'),
      ];
      final library = _TestLibraryService(songs)
        ..deletionResult = (requested) => SongDeletionResult(
          status: SongDeletionStatus.partial,
          deletedSongIds: {requested.first.id},
          message: 'One item could not be deleted.',
        );
      final engine = _RecordingEngine();
      final provider = LibraryProvider(
        library,
        searchService: LibrarySearchService(nativeEngine: engine),
      );
      await provider.loadLibrary();
      await _waitFor(() => engine.updateCount == 1);

      await provider.deleteSongs(['first', 'second']);
      await _waitFor(() => engine.updateCount == 2);

      expect(provider.songs, [songs[1]]);
      expect(engine.indexedSongs, [songs[1]]);
      provider.dispose();
      await Future<void>.delayed(Duration.zero);
    },
  );

  test(
    'LibraryProvider preserves songs and index after cancelled or rejected deletion',
    () async {
      for (final status in [
        SongDeletionStatus.cancelled,
        SongDeletionStatus.rejected,
        SongDeletionStatus.failed,
      ]) {
        final song = _song('song-${status.name}', title: 'Keep Me');
        final library = _TestLibraryService([song])
          ..deletionResult = (_) =>
              SongDeletionResult(status: status, deletedSongIds: const {});
        final engine = _RecordingEngine();
        final provider = LibraryProvider(
          library,
          searchService: LibrarySearchService(nativeEngine: engine),
        );
        await provider.loadLibrary();
        await _waitFor(() => engine.updateCount == 1);

        await provider.deleteSongs([song.id]);

        expect(provider.songs, [song], reason: status.name);
        expect(engine.indexedSongs, [song], reason: status.name);
        expect(engine.updateCount, 1, reason: status.name);
        provider.setSearchQuery('keep me');
        await _waitFor(() => engine.searchedQueries.contains('keep me'));
        expect(provider.songs, [song], reason: status.name);
        provider.dispose();
        await Future<void>.delayed(Duration.zero);
      }
    },
  );

  test(
    'LibraryProvider preserves songs and index after a deletion error',
    () async {
      final song = _song('song', title: 'Keep Me');
      final library = _TestLibraryService([song])
        ..deletionError = StateError('system deletion error');
      final engine = _RecordingEngine();
      final provider = LibraryProvider(
        library,
        searchService: LibrarySearchService(nativeEngine: engine),
      );
      await provider.loadLibrary();
      await _waitFor(() => engine.updateCount == 1);

      await expectLater(
        provider.deleteSongs([song.id]),
        throwsA(isA<StateError>()),
      );

      expect(provider.songs, [song]);
      expect(engine.indexedSongs, [song]);
      expect(engine.updateCount, 1);
      provider.dispose();
      await Future<void>.delayed(Duration.zero);
    },
  );

  test(
    'LibraryProvider uses native IDs, preserves order, and skips Dart search',
    () async {
      final songs = [
        _song('title', title: 'CAFÉ Blue'),
        _song('artist', artist: 'Álvaro Blue'),
        _song('album', album: '東京 Blue'),
        _song('last', title: 'Blue Sky'),
      ];
      final native = _RecordingEngine();
      final fallback = _RecordingEngine();
      final provider = LibraryProvider(
        _TestLibraryService(songs),
        searchService: LibrarySearchService(
          nativeEngine: native,
          fallbackEngine: fallback,
        ),
      );
      await provider.loadLibrary();
      await _waitFor(() => native.updateCount > 0);
      var notifications = 0;
      provider.addListener(() => notifications++);

      for (final (query, expected) in [
        ('café', songs[0]),
        ('álvaro', songs[1]),
        ('東京', songs[2]),
        ('blue', songs[0]),
      ]) {
        final notificationsBeforeSearch = notifications;
        provider.setSearchQuery(query);
        await _waitFor(() => provider.songs.isNotEmpty);
        expect(provider.songs.first, same(expected), reason: query);
        expect(notifications, greaterThan(notificationsBeforeSearch + 1));
      }

      provider.setSearchQuery('blue');
      await _waitFor(() => provider.songs.length == 4);
      expect(provider.songs, songs);
      expect(
        native.searchedQueries,
        containsAll(['café', 'álvaro', '東京', 'blue']),
      );
      expect(fallback.searchedQueries, isEmpty);
      provider.setSearchQuery('');
      expect(provider.songs, same(songs));
      provider.dispose();
      await Future<void>.delayed(Duration.zero);
    },
  );

  test('LibraryProvider debounces rapid queries to the latest query', () async {
    final songs = [
      _song('first', title: 'First'),
      _song('second', title: 'Second'),
      _song('third', title: 'Third'),
    ];
    final engine = _RecordingEngine();
    final provider = LibraryProvider(
      _TestLibraryService(songs),
      searchService: LibrarySearchService(nativeEngine: engine),
    );
    await provider.loadLibrary();
    await _waitFor(() => engine.updateCount > 0);

    provider
      ..setSearchQuery('fir')
      ..setSearchQuery('seco')
      ..setSearchQuery('third');
    await _waitFor(() => provider.songs.length == 1);

    expect(provider.songs, [songs[2]]);
    expect(engine.searchedQueries, ['third']);
    provider.dispose();
    await Future<void>.delayed(Duration.zero);
  });

  test('LibraryProvider ignores an obsolete response', () async {
    final songs = [
      _song('old', title: 'Old result'),
      _song('new', title: 'New result'),
    ];
    final engine = _RecordingEngine();
    final oldSearch = Completer<List<String>>();
    final newSearch = Completer<List<String>>();
    engine.pendingSearches.addAll({'old': oldSearch, 'new': newSearch});
    final provider = LibraryProvider(
      _TestLibraryService(songs),
      searchService: LibrarySearchService(nativeEngine: engine),
    );
    await provider.loadLibrary();
    await _waitFor(() => engine.updateCount > 0);

    provider.setSearchQuery('old');
    await _waitFor(() => engine.searchedQueries.contains('old'));
    provider.setSearchQuery('new');
    await Future<void>.delayed(const Duration(milliseconds: 60));
    oldSearch.complete(['old']);
    await _waitFor(() => engine.searchedQueries.contains('new'));
    expect(provider.songs, isEmpty);
    newSearch.complete(['new']);
    await _waitFor(() => provider.songs.length == 1);

    expect(provider.songs, [songs[1]]);
    provider.dispose();
    await Future<void>.delayed(Duration.zero);
  });

  test(
    'LibraryProvider preserves duplicate IDs and original Song objects',
    () async {
      final nonmatch = _song('duplicate', title: 'Other');
      final firstMatch = _song('duplicate', title: 'Marker one');
      final secondMatch = _song('duplicate', artist: 'Marker two');
      final songs = [nonmatch, firstMatch, secondMatch];
      final engine = _RecordingEngine();
      final provider = LibraryProvider(
        _TestLibraryService(songs),
        searchService: LibrarySearchService(nativeEngine: engine),
      );
      await provider.loadLibrary();
      await _waitFor(() => engine.updateCount > 0);

      provider.setSearchQuery('marker');
      await _waitFor(() => provider.songs.length == 2);

      expect(identical(provider.songs[0], firstMatch), isTrue);
      expect(identical(provider.songs[1], secondMatch), isTrue);
      provider.dispose();
      await Future<void>.delayed(Duration.zero);
    },
  );

  test('LibraryProvider does not notify listeners after dispose', () async {
    final engine = _RecordingEngine();
    final provider = LibraryProvider(
      _TestLibraryService([_song('one', title: 'One')]),
      searchService: LibrarySearchService(nativeEngine: engine),
    );
    var notifications = 0;
    provider.addListener(() => notifications++);

    provider.setSearchQuery('one');
    final notificationsAtDispose = notifications;
    provider.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 60));

    expect(notifications, notificationsAtDispose);
    expect(engine.searchedQueries, isEmpty);
  });

  test(
    'reports an initialization error if the worker exits before ready',
    () async {
      final engine = FfiLibrarySearchEngine(
        libraryPath: '/invalid/airpulse_search_library',
      );

      await expectLater(
        engine.initialize().timeout(const Duration(seconds: 5)),
        throwsA(isA<LibrarySearchFfiException>()),
      );
      await engine.close();
    },
  );

  test('waits for a pending isolate startup when closing', () async {
    final engine = FfiLibrarySearchEngine(
      libraryPath: '/invalid/airpulse_search_library',
    );
    final initialization = engine.initialize();

    await engine.close();
    await expectLater(
      initialization,
      throwsA(isA<LibrarySearchFfiException>()),
    );
  });

  test(
    'copies native result IDs and performs a native search',
    () async {
      final engine = FfiLibrarySearchEngine(libraryPath: _rustLibraryPath);
      addTearDown(engine.close);
      await engine.initialize();
      await engine.updateIndex([]);
      expect(await engine.searchIds(''), isEmpty);
      await engine.updateIndex([
        _song('first', title: 'Café Song'),
        _song('second', artist: 'Unicode 東京'),
      ]);

      expect(await engine.searchIds('café'), ['first']);
      expect(await engine.searchIds('東京'), ['second']);
      expect(await engine.searchIds('missing'), isEmpty);
      expect(await engine.searchIds(''), ['first', 'second']);
      await engine.updateIndex([_song('second', artist: 'Unicode 東京')]);
      expect(await engine.searchIds('café'), isEmpty);
      expect(await engine.searchIds('東京'), ['second']);
    },
    skip: _rustLibraryPath.isEmpty
        ? 'Set AIRPULSE_RUST_LIBRARY to run native FFI integration tests.'
        : false,
  );

  test(
    'Rust shadow catalog supports FFI CRUD, identity resolution, sync, and close',
    () async {
      final engine = FfiLibrarySearchEngine(libraryPath: _rustLibraryPath);
      await engine.initialize();
      await engine.initializeCatalog();
      final android = _catalogTrack(
        CatalogSourceKind.androidMediaStore,
        'shared-origin-id',
        aliases: const [
          CatalogSourceId(
            kind: CatalogSourceKind.androidMediaStore,
            value: '/music/android.mp3',
          ),
        ],
      );
      final macOS = _catalogTrack(
        CatalogSourceKind.macOSFile,
        'shared-origin-id',
      );

      final androidId = await engine.insertCatalogTrack(android);
      final macOSId = await engine.insertCatalogTrack(macOS);
      expect(androidId, isNot(macOSId));
      expect(await engine.getCatalogTrackCount(), 2);
      expect(
        (await engine.getCatalogTrackBySource(android.sourceId))?.trackId,
        androidId,
      );
      expect(
        (await engine.getCatalogTrackBySource(
          const CatalogSourceId(
            kind: CatalogSourceKind.androidMediaStore,
            value: '/music/android.mp3',
          ),
        ))?.trackId,
        androidId,
      );
      expect(
        (await engine.getCatalogTrackBySource(macOS.sourceId))?.trackId,
        macOSId,
      );
      expect(
        await engine.getCatalogTrackBySource(
          const CatalogSourceId(
            kind: CatalogSourceKind.filePicker,
            value: 'absent',
          ),
        ),
        isNull,
      );

      final updatedAndroid = _catalogTrack(
        CatalogSourceKind.androidMediaStore,
        'shared-origin-id',
        title: 'Updated catalog title',
        aliases: android.aliases,
      );
      await engine.updateCatalogTrack(androidId, updatedAndroid);
      expect(
        (await engine.getCatalogTrack(androidId)).track.title,
        'Updated catalog title',
      );
      await expectLater(
        engine.insertCatalogTrack(android),
        throwsA(isA<LibrarySearchFfiException>()),
      );
      await expectLater(
        engine.updateCatalogTrack(999999, android),
        throwsA(isA<LibrarySearchFfiException>()),
      );
      expect((await engine.getAllCatalogTracks()).length, 2);

      final filePicker = _catalogTrack(
        CatalogSourceKind.filePicker,
        'picker-uuid',
      );
      final syncResult = await engine.synchronizeCatalog(1, [
        updatedAndroid,
        filePicker,
      ]);
      expect(syncResult, isA<CatalogSyncResult>());
      final deliveredSync = syncResult as CatalogSyncResult;
      expect(deliveredSync.revision, 1);
      expect(deliveredSync.inserted, 1);
      expect(deliveredSync.updated, 0);
      expect(deliveredSync.removed, 1);
      expect(await engine.getCatalogTrackCount(), 2);
      final staleSync = await engine.synchronizeCatalog(1, const []);
      expect(staleSync, isA<CatalogSyncNotApplied>());
      expect((staleSync as CatalogSyncNotApplied).statusCode, 12);
      expect(await engine.getCatalogTrackCount(), 2);
      expect(
        (await engine.getCatalogTrackBySource(
          filePicker.sourceId,
        ))?.track.sourceId,
        filePicker.sourceId,
      );

      await engine.removeCatalogTrack(androidId);
      await expectLater(
        engine.getCatalogTrack(androidId),
        throwsA(isA<LibrarySearchFfiException>()),
      );
      await engine.clearCatalog();
      expect(await engine.getAllCatalogTracks(), isEmpty);
      await engine.close();
      await expectLater(
        engine.getCatalogTrackCount(),
        throwsA(isA<StateError>()),
      );
    },
    skip: _rustLibraryPath.isEmpty
        ? 'Set AIRPULSE_RUST_LIBRARY to run native FFI integration tests.'
        : false,
  );

  test(
    'reports applied snapshot when result delivery callback fails',
    () async {
      final engine = FfiLibrarySearchEngine(
        libraryPath: _rustLibraryPath,
        failCatalogResultCallbackForTesting: true,
      );
      addTearDown(engine.close);
      await engine.initialize();
      await engine.initializeCatalog();

      final outcome = await engine.synchronizeCatalog(1, [
        _catalogTrack(CatalogSourceKind.filePicker, 'callback-failure'),
      ]);
      expect(outcome, isA<CatalogSyncResultDeliveryFailure>());
      expect(outcome.applied, isTrue);
      expect(
        (outcome as CatalogSyncResultDeliveryFailure).resultDelivered,
        isFalse,
      );
      expect(await engine.getCatalogTrackCount(), 1);

      final duplicateRevision = await engine.synchronizeCatalog(1, const []);
      expect(duplicateRevision, isA<CatalogSyncNotApplied>());
      expect((duplicateRevision as CatalogSyncNotApplied).statusCode, 12);
      await engine.close();
    },
    skip: _rustLibraryPath.isEmpty
        ? 'Set AIRPULSE_RUST_LIBRARY to run native FFI integration tests.'
        : false,
  );

  test(
    'settles an interrupted sync as unknown and reclaims its owner once',
    () async {
      final engine = FfiLibrarySearchEngine(
        libraryPath: _rustLibraryPath,
        terminateWorkerAfterCatalogSyncForTesting: true,
      );
      await engine.initialize();
      final ownerId = engine.ownerIdForTesting!;
      final createForOwner = DynamicLibrary.open(_rustLibraryPath)
          .lookupFunction<Uint64 Function(Uint64), int Function(int)>(
            'airpulse_search_index_create_for_owner',
          );

      final outcome = await engine
          .synchronizeCatalog(1, [
            _catalogTrack(CatalogSourceKind.filePicker, 'worker-exit'),
          ])
          .timeout(const Duration(seconds: 2));
      expect(outcome, isA<CatalogSyncOutcomeUnknown>());
      expect(outcome.applied, isNull);
      expect(createForOwner(ownerId), 0);
      await engine.close().timeout(const Duration(seconds: 2));
      await engine.close();
      expect(engine.ownerIdForTesting, isNull);
    },
    skip: _rustLibraryPath.isEmpty
        ? 'Set AIRPULSE_RUST_LIBRARY to run native FFI integration tests.'
        : false,
  );

  test(
    'LibraryProvider uses Rust FFI results and rebuilds original Songs',
    () async {
      final songs = [
        _song('first', title: 'Café Song'),
        _song('second', artist: 'Álvaro'),
        _song('third', album: '東京 Nights'),
      ];
      final fallback = _RecordingEngine();
      final provider = LibraryProvider(
        _TestLibraryService(songs),
        searchService: LibrarySearchService(
          nativeEngine: FfiLibrarySearchEngine(libraryPath: _rustLibraryPath),
          fallbackEngine: fallback,
        ),
      );
      addTearDown(provider.dispose);
      await provider.loadLibrary();
      provider.setSearchQuery('東京');
      await _waitFor(() => provider.songs.length == 1);

      expect(identical(provider.songs.single, songs[2]), isTrue);
      expect(fallback.searchedQueries, isEmpty);
      provider.setSearchQuery('');
      expect(provider.songs, same(songs));
    },
    skip: _rustLibraryPath.isEmpty
        ? 'Set AIRPULSE_RUST_LIBRARY to run native FFI integration tests.'
        : false,
  );

  test(
    'LibraryProvider mirrors Rust catalog without changing visible Songs',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final songs = [
        _song('1001', title: 'First visible Song'),
        _song('1002', title: 'Second visible Song'),
      ];
      final searchService = LibrarySearchService(
        nativeEngine: FfiLibrarySearchEngine(libraryPath: _rustLibraryPath),
        fallbackEngine: DartLibrarySearchEngine(),
      );
      final provider = LibraryProvider(
        _TestLibraryService(songs),
        searchService: searchService,
      );
      addTearDown(provider.dispose);

      await provider.loadLibrary();
      await _waitForAsync(
        () async => await searchService.shadowCatalogCount() == songs.length,
      );

      expect(provider.songs, same(songs));
      expect(
        (await searchService.resolveShadowCatalogSource(
          const CatalogSourceId(
            kind: CatalogSourceKind.androidMediaStore,
            value: '1001',
          ),
        ))?.track.title,
        songs[0].title,
      );

      provider.setSearchQuery('first visible');
      await _waitFor(() => provider.songs.length == 1);
      expect(identical(provider.songs.single, songs[0]), isTrue);
      provider.setSearchQuery('');
      expect(provider.songs, same(songs));
    },
    skip: _rustLibraryPath.isEmpty
        ? 'Set AIRPULSE_RUST_LIBRARY to run native FFI integration tests.'
        : false,
  );

  test(
    'LibraryProvider keeps Dart library usable when Rust catalog fails',
    () async {
      final songs = [_song('one', title: 'Fallback catalog song')];
      final provider = LibraryProvider(
        _TestLibraryService(songs),
        searchService: LibrarySearchService(
          nativeEngine: FfiLibrarySearchEngine(
            libraryPath: '/invalid/airpulse_search_library',
          ),
          fallbackEngine: DartLibrarySearchEngine(),
        ),
      );
      addTearDown(provider.dispose);

      await provider.loadLibrary();
      expect(provider.songs, same(songs));
      provider.setSearchQuery('fallback catalog');
      await _waitFor(() => provider.songs.length == 1);
      expect(provider.songs.single, same(songs.single));
    },
  );

  test(
    'surfaces native search errors and keeps the index usable',
    () async {
      final engine = FfiLibrarySearchEngine(libraryPath: _rustLibraryPath);
      addTearDown(engine.close);
      await engine.initialize();
      await engine.updateIndex([_song('one', title: 'Searchable')]);

      await expectLater(
        engine.searchIds('q' * (1024 * 1024 + 1)),
        throwsA(isA<LibrarySearchFfiException>()),
      );
      expect(await engine.searchIds('searchable'), ['one']);
    },
    skip: _rustLibraryPath.isEmpty
        ? 'Set AIRPULSE_RUST_LIBRARY to run native FFI integration tests.'
        : false,
  );

  test(
    'destroys the native index and settles pending work before close completes',
    () async {
      final engine = FfiLibrarySearchEngine(libraryPath: _rustLibraryPath);
      await engine.initialize();
      await engine.updateIndex([_song('one', title: 'Searchable')]);

      final pendingSearch = engine.searchIds('searchable');
      await engine.close();
      expect(await pendingSearch, ['one']);
      await engine.close();
      await expectLater(
        engine.searchIds('searchable'),
        throwsA(isA<StateError>()),
      );
    },
    skip: _rustLibraryPath.isEmpty
        ? 'Set AIRPULSE_RUST_LIBRARY to run native FFI integration tests.'
        : false,
  );

  test(
    'cleans native resources when the initialized worker exits unexpectedly',
    () async {
      final engine = FfiLibrarySearchEngine(libraryPath: _rustLibraryPath);
      await engine.initialize();
      await engine.updateIndex([_song('one', title: 'Searchable')]);
      final ownerId = engine.ownerIdForTesting!;

      final library = DynamicLibrary.open(_rustLibraryPath);
      final createForOwner = library
          .lookupFunction<Uint64 Function(Uint64), int Function(int)>(
            'airpulse_search_index_create_for_owner',
          );
      final destroyIndex = library
          .lookupFunction<Int32 Function(Uint64), int Function(int)>(
            'airpulse_search_index_destroy',
          );
      final probeIndex = createForOwner(ownerId);
      expect(probeIndex, isNot(0));
      expect(destroyIndex(probeIndex), 0);

      await engine.terminateWorkerUnexpectedlyForTesting();

      expect(createForOwner(ownerId), 0);
      await engine.close();
    },
    skip: _rustLibraryPath.isEmpty
        ? 'Set AIRPULSE_RUST_LIBRARY to run native FFI integration tests.'
        : false,
  );
}
