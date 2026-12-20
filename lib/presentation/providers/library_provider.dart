import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:file_picker/file_picker.dart';
import 'package:uuid/uuid.dart';
import '../../domain/entities/song.dart';
import '../../domain/entities/song_deletion_result.dart';
import '../../domain/entities/album.dart';
import '../../domain/entities/artist.dart';
import '../../domain/entities/playlist.dart';
import '../../services/library_service.dart';
import '../../services/library_search_service.dart';
import '../../services/library_catalog_shadow.dart';
import '../../core/debug/performance_metrics.dart';

class LibraryProvider extends ChangeNotifier {
  final LibraryService _libraryService;
  final LibrarySearchService _searchService;

  List<Song> _songs = [];
  Map<String, List<Song>> _songsById = const {};
  List<Song> _searchResults = const [];
  List<Album> _albums = [];
  List<Artist> _artists = [];
  List<Playlist> _playlists = [];
  bool _isLoading = false;
  bool _refreshPending = false;
  Completer<void>? _pendingRefreshCompleter;
  Completer<void>? _pendingLoadCompleter;
  bool _permissionsRequested = false;
  bool _disposed = false;
  bool _cancelled = false;
  bool _hasSuccessfulLoad = false;
  int _loadGeneration = 0;
  int _libraryRevision = 0;
  int _searchRevision = 0;
  bool _searchIndexDirty = false;
  final Map<String, Song> _filePickerSongs = {};
  List<Song> _indexedSongs = const [];
  List<Song>? _pendingIndexSongs;
  Timer? _searchDebounce;
  String? _pendingSearchQuery;
  int? _pendingSearchRevision;
  bool _pendingSearchReady = false;
  bool _searchInFlight = false;
  String? _error;
  String _searchQuery = '';

  LibraryProvider(this._libraryService, {LibrarySearchService? searchService})
    : _searchService = searchService ?? LibrarySearchService() {
    unawaited(_initializeSearchEngine());
  }

  List<Song> get songs => _searchQuery.isEmpty ? _songs : _searchResults;

  List<Album> get albums {
    if (_searchQuery.isEmpty) return _albums;
    final q = _searchQuery.toLowerCase();
    return _albums
        .where(
          (a) =>
              a.title.toLowerCase().contains(q) ||
              a.artist.toLowerCase().contains(q),
        )
        .toList();
  }

  List<Artist> get artists {
    if (_searchQuery.isEmpty) return _artists;
    final q = _searchQuery.toLowerCase();
    return _artists.where((a) => a.name.toLowerCase().contains(q)).toList();
  }

  List<Playlist> get playlists => _playlists;
  bool get isLoading => _isLoading;
  String? get error => _error;
  bool get isCancelled => _cancelled;

  /// 'idle', 'loading', 'success', 'failed', or 'cancelled'.
  ///
  /// Load Futures preserve `Future<void>` for compatibility. Success is
  /// normal completion with [error] == null and [isCancelled] == false.
  /// Failure is normal completion with [error] set. Dispose is normal
  /// completion with [isCancelled] == true.
  String get loadStatus => _disposed && _cancelled
      ? 'cancelled'
      : _isLoading
      ? 'loading'
      : _error != null
      ? 'failed'
      : _hasSuccessfulLoad
      ? 'success'
      : 'idle';
  String get searchQuery => _searchQuery;

  Future<void> loadLibrary() {
    if (_disposed) {
      _cancelled = true;
      return Future<void>.value();
    }
    if (_isLoading) {
      _refreshPending = true;
      _pendingRefreshCompleter ??= Completer<void>();
      return _pendingRefreshCompleter!.future;
    }

    final completer = Completer<void>();
    _pendingLoadCompleter = completer;
    _runLoadLoop();
    return completer.future;
  }

  Future<void> _runLoadLoop() async {
    final generation = ++_loadGeneration;
    final loadStopwatch = AirPulsePerformanceMetrics.isEnabled
        ? AirPulsePerformanceMetrics.stopwatch()
        : null;
    var permissionErrors = 0;
    var songCount = 0;
    var albumCount = 0;
    var artistCount = 0;
    _isLoading = true;
    _cancelled = false;
    _error = null;
    if (!_disposed) notifyListeners();

    do {
      if (_disposed || generation != _loadGeneration) break;
      _refreshPending = false;
      _error = null;
      try {
        if (!_permissionsRequested) {
          final permissionStopwatch = AirPulsePerformanceMetrics.isEnabled
              ? AirPulsePerformanceMetrics.stopwatch()
              : null;
          _permissionsRequested = true;
          await _libraryService.requestPermissions();
          if (AirPulsePerformanceMetrics.isEnabled) {
            AirPulsePerformanceMetrics.log(
              'library_permission_request',
              stopwatch: permissionStopwatch,
            );
          }
          if (_disposed || generation != _loadGeneration) break;
        }
        final revisionAtFetch = _libraryRevision;
        final songsStopwatch = AirPulsePerformanceMetrics.isEnabled
            ? AirPulsePerformanceMetrics.stopwatch()
            : null;
        final fetchedSongs = await _libraryService.getAllSongs();
        if (AirPulsePerformanceMetrics.isEnabled) {
          songCount = fetchedSongs.length;
          AirPulsePerformanceMetrics.log(
            'library_songs_fetch',
            stopwatch: songsStopwatch,
            songs: songCount,
          );
        }
        if (_disposed || generation != _loadGeneration) break;
        if (revisionAtFetch != _libraryRevision) {
          _refreshPending = true;
          continue;
        }
        final songs = _mergeFilePickerSongs(fetchedSongs);
        final catalogChanged = !_sameCatalog(_songs, songs);
        if (catalogChanged || !_hasSuccessfulLoad) {
          final indexChanged = !_sameSearchIndex(_songs, songs);
          _songs = songs;
          if (catalogChanged) _libraryRevision++;
          _rebuildSongLookup();
          _refreshSearchResults();
          if (catalogChanged) _synchronizeSearchIndex(indexChanged);
          _scheduleCatalogShadowSync(songs);
        } else if (_searchIndexDirty) {
          _scheduleSearchIndexUpdate();
        }
        final albumsStopwatch = AirPulsePerformanceMetrics.isEnabled
            ? AirPulsePerformanceMetrics.stopwatch()
            : null;
        final albums = await _libraryService.getAllAlbums(_songs);
        if (AirPulsePerformanceMetrics.isEnabled) {
          albumCount = albums.length;
          AirPulsePerformanceMetrics.log(
            'library_album_grouping',
            stopwatch: albumsStopwatch,
            albums: albumCount,
          );
        }
        if (_disposed || generation != _loadGeneration) break;
        _albums = albums;
        final artistsStopwatch = AirPulsePerformanceMetrics.isEnabled
            ? AirPulsePerformanceMetrics.stopwatch()
            : null;
        final artists = await _libraryService.getAllArtists(_songs);
        if (AirPulsePerformanceMetrics.isEnabled) {
          artistCount = artists.length;
          AirPulsePerformanceMetrics.log(
            'library_artist_grouping',
            stopwatch: artistsStopwatch,
            artists: artistCount,
          );
        }
        if (_disposed || generation != _loadGeneration) break;
        _artists = artists;
        final playlists = await _libraryService.getAllPlaylists();
        if (_disposed || generation != _loadGeneration) break;
        _playlists = playlists;
        if (generation == _loadGeneration && !_disposed) {
          _hasSuccessfulLoad = true;
        }
      } catch (e) {
        if (AirPulsePerformanceMetrics.isEnabled) permissionErrors++;
        if (!_disposed && generation == _loadGeneration) {
          _error = e.toString();
        }
      }
    } while (_refreshPending);

    if (_disposed) {
      _cancelled = true;
      _isLoading = false;
      if (AirPulsePerformanceMetrics.isEnabled) {
        AirPulsePerformanceMetrics.log(
          'library_load',
          stopwatch: loadStopwatch,
          songs: songCount,
          albums: albumCount,
          artists: artistCount,
          errors: permissionErrors,
          status: permissionErrors == 0 ? 'success' : 'failed',
        );
      }
      _completePendingRefresh();
      _completePendingLoad();
      return;
    }
    if (generation != _loadGeneration) {
      _completePendingLoad();
      return;
    }

    _isLoading = false;
    _completePendingRefresh();
    _completePendingLoad();
    if (!_disposed) notifyListeners();
  }

  void _completePendingLoad() {
    final pendingCompleter = _pendingLoadCompleter;
    _pendingLoadCompleter = null;
    if (pendingCompleter != null && !pendingCompleter.isCompleted) {
      pendingCompleter.complete();
    }
  }

  void _completePendingRefresh() {
    final pendingCompleter = _pendingRefreshCompleter;
    _pendingRefreshCompleter = null;
    if (pendingCompleter != null && !pendingCompleter.isCompleted) {
      pendingCompleter.complete();
    }
  }

  void setSearchQuery(String query) {
    if (_disposed) return;
    final stopwatch = AirPulsePerformanceMetrics.isEnabled
        ? AirPulsePerformanceMetrics.stopwatch()
        : null;
    _searchQuery = query;
    final revision = ++_searchRevision;
    _searchDebounce?.cancel();
    _searchDebounce = null;
    _pendingSearchQuery = null;
    _pendingSearchRevision = null;
    _pendingSearchReady = false;
    if (query.isEmpty) {
      _searchResults = _songs;
    } else if (_searchIndexDirty) {
      _searchResults = _filterSongs(_songs, query);
    } else {
      _searchResults = const [];
      _queueNativeSearch(query, revision);
    }
    if (AirPulsePerformanceMetrics.isEnabled) {
      AirPulsePerformanceMetrics.log(
        'library_search_request',
        stopwatch: stopwatch,
        status: 'success',
      );
    }
    notifyListeners();
  }

  Future<void> createPlaylist(String name) async {
    final playlist = await _libraryService.createPlaylist(name);
    if (_disposed) return;
    _playlists = [..._playlists, playlist];
    notifyListeners();
  }

  Future<void> addSongToPlaylist(String playlistId, Song song) async {
    await _libraryService.addSongToPlaylist(playlistId, song);
    if (_disposed) return;
    await _refreshPlaylists();
  }

  Future<void> addSongsFromFiles() async {
    final result = await FilePicker.platform.pickFiles(
      allowMultiple: true,
      type: FileType.audio,
    );
    if (_disposed) return;
    if (result == null || result.files.isEmpty) return;

    const uuid = Uuid();
    final newSongs = result.files.where((f) => f.path != null).map((f) {
      final path = f.path!;
      final name = f.name.replaceAll(RegExp(r'\.[^.]+$'), '');
      return Song(
        id: uuid.v4(),
        title: name,
        artist: 'Desconocido',
        album: 'Desconocido',
        filePath: path,
        duration: Duration.zero,
        dateAdded: DateTime.now(),
      );
    }).toList();

    addSongsToCatalog(newSongs);
  }

  void addSongsToCatalog(List<Song> songs) {
    if (_disposed || songs.isEmpty) return;
    for (final song in songs) {
      _filePickerSongs[song.id] = song;
    }
    _applyLibraryMutation([..._songs, ...songs]);
  }

  Future<void> deletePlaylist(String playlistId) async {
    await _libraryService.deletePlaylist(playlistId);
    if (_disposed) return;
    _playlists = _playlists.where((p) => p.id != playlistId).toList();
    notifyListeners();
  }

  Future<SongDeletionResult> deleteSongs(List<String> ids) async {
    final idSet = ids.toSet();
    final toDelete = _songs.where((s) => idSet.contains(s.id)).toList();
    if (toDelete.isEmpty) {
      return SongDeletionResult(
        status: SongDeletionStatus.completed,
        deletedSongIds: const {},
      );
    }
    final result = await _libraryService.deleteSongsFromDevice(toDelete);
    if (_disposed) return result;
    if (result.status == SongDeletionStatus.failed ||
        result.status == SongDeletionStatus.rejected ||
        result.status == SongDeletionStatus.partial) {
      debugPrint(
        'LibraryProvider: song deletion ${result.status.name}: '
        '${result.message ?? 'No songs were confirmed as deleted.'}',
      );
    }
    if (!idSet.containsAll(result.deletedSongIds)) {
      return SongDeletionResult(
        status: SongDeletionStatus.failed,
        deletedSongIds: const {},
        message: 'The deletion response included unrequested song IDs.',
      );
    }
    if (result.status == SongDeletionStatus.completed &&
        !result.deletedSongIds.containsAll(toDelete.map((song) => song.id))) {
      debugPrint(
        'LibraryProvider: completed deletion response omitted requested IDs.',
      );
      return SongDeletionResult(
        status: SongDeletionStatus.failed,
        deletedSongIds: const {},
        message: 'The deletion response omitted requested song IDs.',
      );
    }
    final confirmedIds = result.deletedSongIds;
    if (confirmedIds.isEmpty) return result;
    _filePickerSongs.removeWhere((id, _) => confirmedIds.contains(id));
    _applyLibraryMutation(
      _songs.where((song) => !confirmedIds.contains(song.id)).toList(),
    );
    return result;
  }

  Future<void> _refreshPlaylists() async {
    _playlists = await _libraryService.getAllPlaylists();
    if (_disposed) return;
    notifyListeners();
  }

  Future<void> _initializeSearchEngine() async {
    try {
      await _searchService.initialize();
    } catch (error, stackTrace) {
      _reportSearchFailure('initialize', error, stackTrace);
    }
  }

  void _refreshSearchResults() {
    _searchResults = _searchQuery.isEmpty ? _songs : const [];
  }

  List<Song> _mergeFilePickerSongs(List<Song> fetchedSongs) {
    final fetchedPaths = fetchedSongs.map((song) => song.filePath).toSet();
    _filePickerSongs.removeWhere(
      (_, song) => fetchedPaths.contains(song.filePath),
    );
    if (_filePickerSongs.isEmpty) return fetchedSongs;
    final additions = _filePickerSongs.values.where(
      (song) => !fetchedPaths.contains(song.filePath),
    );
    return [...fetchedSongs, ...additions];
  }

  void _applyLibraryMutation(List<Song> songs) {
    if (_sameCatalog(_songs, songs)) return;
    final indexChanged = !_sameSearchIndex(_songs, songs);
    _songs = songs;
    _libraryRevision++;
    if (_isLoading) _refreshPending = true;
    _rebuildSongLookup();
    _refreshSearchResults();
    _synchronizeSearchIndex(indexChanged);
    _scheduleCatalogShadowSync(songs);
    notifyListeners();
  }

  void _scheduleCatalogShadowSync(List<Song> songs) {
    if (!_searchService.supportsShadowCatalog) return;
    final tracks = songs.map(_toCatalogTrack).toList(growable: false);
    unawaited(
      _searchService
          .synchronizeShadowCatalog(tracks)
          .then<void>((result) {
            switch (result) {
              case CatalogSyncResult():
                debugPrint(
                  'LibraryProvider: Rust shadow catalog revision='
                  '${result.revision}, count=${tracks.length}, '
                  'inserted=${result.inserted}, updated=${result.updated}, '
                  'removed=${result.removed}.',
                );
              case CatalogSyncResultDeliveryFailure():
                debugPrint(
                  'LibraryProvider: Rust shadow catalog revision='
                  '${result.revision} was applied, but result counters '
                  'could not be delivered.',
                );
              case CatalogSyncNotApplied():
                debugPrint(
                  'LibraryProvider: Rust shadow catalog revision='
                  '${result.revision} was not applied '
                  '(status ${result.statusCode}): ${result.message}',
                );
              case CatalogSyncOutcomeUnknown():
                debugPrint(
                  'LibraryProvider: Rust shadow catalog revision='
                  '${result.revision} may have been applied; '
                  'the outcome is unknown: ${result.message}',
                );
            }
          })
          .catchError((Object error, StackTrace stackTrace) {
            debugPrint(
              'LibraryProvider: Rust shadow catalog sync failed: '
              '$error\n$stackTrace',
            );
          }),
    );
  }

  CatalogTrack _toCatalogTrack(Song song) {
    final CatalogSourceId sourceId;
    final List<CatalogSourceId> aliases;
    if (_filePickerSongs.containsKey(song.id)) {
      sourceId = CatalogSourceId(
        kind: CatalogSourceKind.filePicker,
        value: song.id,
      );
      aliases = [
        CatalogSourceId(
          kind: CatalogSourceKind.filePicker,
          value: song.filePath,
        ),
      ];
    } else if (defaultTargetPlatform == TargetPlatform.android) {
      sourceId = CatalogSourceId(
        kind: CatalogSourceKind.androidMediaStore,
        value: song.id,
      );
      aliases = [
        CatalogSourceId(
          kind: CatalogSourceKind.androidMediaStore,
          value: song.filePath,
        ),
      ];
    } else if (defaultTargetPlatform == TargetPlatform.macOS) {
      // macOS currently uses the file path as its provisional primary identity.
      // It may change after moves or renames and is not persistent identity.
      // A durable strategy must be evaluated before Fase 3.3 persistence.
      sourceId = CatalogSourceId(
        kind: CatalogSourceKind.macOSFile,
        value: song.filePath,
      );
      aliases = [
        CatalogSourceId(kind: CatalogSourceKind.macOSFile, value: song.id),
      ];
    } else {
      sourceId = CatalogSourceId(kind: CatalogSourceKind.other, value: song.id);
      aliases = [
        CatalogSourceId(kind: CatalogSourceKind.other, value: song.filePath),
      ];
    }

    return CatalogTrack(
      sourceId: sourceId,
      aliases: aliases,
      title: song.title,
      artist: song.artist,
      album: song.album,
      fileReference: song.filePath,
      durationMilliseconds: song.duration.inMilliseconds,
      artworkReference: song.artworkPath,
      trackNumber: song.trackNumber,
      dateAdded: song.dateAdded,
    );
  }

  void _synchronizeSearchIndex(bool indexChanged) {
    if (indexChanged || _searchIndexDirty) {
      _scheduleSearchIndexUpdate();
      return;
    }

    final revision = _invalidatePendingSearch();
    if (_searchQuery.isNotEmpty) {
      _queueNativeSearch(_searchQuery, revision);
    }
  }

  int _invalidatePendingSearch() {
    final revision = ++_searchRevision;
    _searchDebounce?.cancel();
    _searchDebounce = null;
    _pendingSearchQuery = null;
    _pendingSearchRevision = null;
    _pendingSearchReady = false;
    return revision;
  }

  bool _sameCatalog(List<Song> first, List<Song> second) {
    if (first.length != second.length) return false;
    for (var index = 0; index < first.length; index++) {
      final a = first[index];
      final b = second[index];
      if (a.id != b.id ||
          a.title != b.title ||
          a.artist != b.artist ||
          a.album != b.album ||
          a.filePath != b.filePath ||
          a.duration != b.duration ||
          a.artworkPath != b.artworkPath ||
          a.trackNumber != b.trackNumber ||
          a.dateAdded != b.dateAdded) {
        return false;
      }
    }
    return true;
  }

  bool _sameSearchIndex(List<Song> first, List<Song> second) {
    if (first.length != second.length) return false;
    for (var index = 0; index < first.length; index++) {
      final a = first[index];
      final b = second[index];
      if (a.id != b.id ||
          a.title != b.title ||
          a.artist != b.artist ||
          a.album != b.album) {
        return false;
      }
    }
    return true;
  }

  void _scheduleSearchIndexUpdate() {
    final revision = _invalidatePendingSearch();
    final songs = List<Song>.of(_songs, growable: false);
    if (_sameSearchIndex(_indexedSongs, songs) &&
        (_pendingIndexSongs == null ||
            _sameSearchIndex(_pendingIndexSongs!, songs))) {
      if (_searchQuery.isNotEmpty) {
        if (_searchIndexDirty) {
          _searchResults = _filterSongs(_songs, _searchQuery);
          notifyListeners();
        } else {
          _queueNativeSearch(_searchQuery, revision);
        }
      }
      return;
    }
    _searchIndexDirty = true;
    _pendingIndexSongs = songs;
    unawaited(
      _searchService
          .updateIndex(songs)
          .then((_) {
            _indexedSongs = songs;
            _searchIndexDirty = !_sameSearchIndex(_indexedSongs, _songs);
            if (identical(_pendingIndexSongs, songs)) {
              _pendingIndexSongs = null;
            }
            if (!_disposed &&
                _searchQuery.isNotEmpty &&
                revision == _searchRevision) {
              _queueNativeSearch(_searchQuery, revision);
            }
          })
          .catchError((Object error, StackTrace stackTrace) {
            if (identical(_pendingIndexSongs, songs)) {
              _pendingIndexSongs = null;
            }
            _searchIndexDirty = !_sameSearchIndex(_indexedSongs, _songs);
            _reportSearchFailure('update index', error, stackTrace);
            if (!_disposed &&
                _searchQuery.isNotEmpty &&
                revision == _searchRevision) {
              _searchResults = _filterSongs(_songs, _searchQuery);
              notifyListeners();
            }
          }),
    );
  }

  void _queueNativeSearch(String query, int revision) {
    _searchDebounce?.cancel();
    _pendingSearchQuery = query;
    _pendingSearchRevision = revision;
    _pendingSearchReady = false;
    _searchDebounce = Timer(const Duration(milliseconds: 40), () {
      _searchDebounce = null;
      _pendingSearchReady = true;
      _dispatchPendingSearch();
    });
  }

  void _dispatchPendingSearch() {
    if (_disposed || _searchInFlight || !_pendingSearchReady) return;
    final query = _pendingSearchQuery;
    final revision = _pendingSearchRevision;
    if (query == null || revision == null) return;

    _pendingSearchQuery = null;
    _pendingSearchRevision = null;
    _pendingSearchReady = false;
    _searchInFlight = true;
    unawaited(_runNativeSearch(query, revision));
  }

  Future<void> _runNativeSearch(String query, int revision) async {
    try {
      final ids = await _searchService.searchIds(query);
      if (_isCurrentSearch(query, revision)) {
        _searchResults = _rebuildSongsFromIds(ids, query);
        notifyListeners();
      }
    } catch (error, stackTrace) {
      _reportSearchFailure('search', error, stackTrace);
      if (_isCurrentSearch(query, revision)) {
        _searchResults = _filterSongs(_songs, query);
        notifyListeners();
      }
    } finally {
      _searchInFlight = false;
      _dispatchPendingSearch();
    }
  }

  bool _isCurrentSearch(String query, int revision) =>
      !_disposed && revision == _searchRevision && query == _searchQuery;

  List<Song> _rebuildSongsFromIds(List<String> ids, String query) {
    final duplicateOffsets = <String, int>{};
    final results = <Song>[];
    for (final id in ids) {
      final candidates = _songsById[id];
      if (candidates == null || candidates.isEmpty) {
        throw StateError('The native search returned an unknown song ID.');
      }
      if (candidates.length == 1) {
        results.add(candidates.first);
        continue;
      }

      var index = duplicateOffsets[id] ?? 0;
      while (index < candidates.length && !_matches(candidates[index], query)) {
        index++;
      }
      if (index == candidates.length) {
        throw StateError(
          'The native search returned an unmatched duplicate song ID.',
        );
      }
      results.add(candidates[index]);
      duplicateOffsets[id] = index + 1;
    }
    return results;
  }

  void _rebuildSongLookup() {
    final songsById = <String, List<Song>>{};
    for (final song in _songs) {
      songsById.putIfAbsent(song.id, () => <Song>[]).add(song);
    }
    _songsById = songsById;
  }

  bool _matches(Song song, String query) {
    final normalizedQuery = query.toLowerCase();
    return song.title.toLowerCase().contains(normalizedQuery) ||
        song.artist.toLowerCase().contains(normalizedQuery) ||
        song.album.toLowerCase().contains(normalizedQuery);
  }

  List<Song> _filterSongs(List<Song> songs, String query) {
    if (query.isEmpty) return songs;
    return songs.where((song) => _matches(song, query)).toList();
  }

  void _reportSearchFailure(
    String operation,
    Object error,
    StackTrace stackTrace,
  ) {
    debugPrint(
      'LibraryProvider: search $operation failed: $error\n$stackTrace',
    );
  }

  @override
  void dispose() {
    _disposed = true;
    _searchDebounce?.cancel();
    _searchDebounce = null;
    _pendingSearchQuery = null;
    _pendingSearchRevision = null;
    _pendingSearchReady = false;
    _cancelled = true;
    _isLoading = false;
    _refreshPending = false;
    _loadGeneration++;
    _completePendingRefresh();
    _completePendingLoad();
    unawaited(
      _searchService.close().catchError((Object error, StackTrace stackTrace) {
        _reportSearchFailure('close', error, stackTrace);
      }),
    );
    super.dispose();
  }
}
