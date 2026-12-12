import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:file_picker/file_picker.dart';
import 'package:uuid/uuid.dart';
import '../../domain/entities/song.dart';
import '../../domain/entities/album.dart';
import '../../domain/entities/artist.dart';
import '../../domain/entities/playlist.dart';
import '../../services/library_service.dart';
import '../../services/library_search_service.dart';
import '../../core/debug/performance_metrics.dart';

class LibraryProvider extends ChangeNotifier {
  final LibraryService _libraryService;
  final LibrarySearchService _searchService;

  List<Song> _songs = [];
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
  int _searchRevision = 0;
  String? _error;
  String _searchQuery = '';

  LibraryProvider(
    this._libraryService, {
    LibrarySearchService? searchService,
  }) : _searchService = searchService ?? LibrarySearchService() {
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
        final songsStopwatch = AirPulsePerformanceMetrics.isEnabled
            ? AirPulsePerformanceMetrics.stopwatch()
            : null;
        final songs = await _libraryService.getAllSongs();
        if (AirPulsePerformanceMetrics.isEnabled) {
          songCount = songs.length;
          AirPulsePerformanceMetrics.log(
            'library_songs_fetch',
            stopwatch: songsStopwatch,
            songs: songCount,
          );
        }
        if (_disposed || generation != _loadGeneration) break;
        _songs = songs;
        _refreshSearchResults();
        _scheduleSearchIndexUpdate();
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
    _refreshSearchResults();
    final revision = ++_searchRevision;
    if (AirPulsePerformanceMetrics.isEnabled) {
      AirPulsePerformanceMetrics.log(
        'library_search_filter',
        stopwatch: stopwatch,
        status: 'success',
      );
    }
    notifyListeners();
    if (query.isNotEmpty) _runNativeSearch(query, revision);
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

    _songs = [..._songs, ...newSongs];
    _refreshSearchResults();
    _scheduleSearchIndexUpdate();
    notifyListeners();
  }

  Future<void> deletePlaylist(String playlistId) async {
    await _libraryService.deletePlaylist(playlistId);
    if (_disposed) return;
    _playlists = _playlists.where((p) => p.id != playlistId).toList();
    notifyListeners();
  }

  Future<void> deleteSongs(List<String> ids) async {
    final idSet = ids.toSet();
    final toDelete = _songs.where((s) => idSet.contains(s.id)).toList();
    await _libraryService.deleteSongsFromDevice(toDelete);
    if (_disposed) return;
    _songs = _songs.where((s) => !idSet.contains(s.id)).toList();
    _refreshSearchResults();
    _scheduleSearchIndexUpdate();
    notifyListeners();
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
    _searchResults = _filterSongs(_songs, _searchQuery);
  }

  void _scheduleSearchIndexUpdate() {
    final revision = ++_searchRevision;
    final snapshot = List<Song>.unmodifiable(_songs);
    unawaited(
      _searchService
          .updateIndex(snapshot)
          .then((_) {
            if (!_disposed &&
                _searchQuery.isNotEmpty &&
                revision == _searchRevision) {
              _runNativeSearch(_searchQuery, revision);
            }
          })
          .catchError((Object error, StackTrace stackTrace) {
            _reportSearchFailure('update index', error, stackTrace);
          }),
    );
  }

  void _runNativeSearch(String query, int revision) {
    unawaited(
      _searchService
          .searchIds(query)
          .then((ids) {
            if (_disposed ||
                revision != _searchRevision ||
                query != _searchQuery) {
              return;
            }
            final idCounts = <String, int>{};
            for (final song in _songs) {
              idCounts.update(song.id, (count) => count + 1, ifAbsent: () => 1);
            }
            if (idCounts.values.any((count) => count > 1)) return;

            final songsById = {for (final song in _songs) song.id: song};
            final nativeResults = <Song>[];
            for (final id in ids) {
              final song = songsById[id];
              if (song == null) return;
              nativeResults.add(song);
            }
            final referenceResults = _filterSongs(_songs, query);
            final preservesReferenceResults =
                nativeResults.length == referenceResults.length &&
                List<bool>.generate(
                  nativeResults.length,
                  (index) => identical(
                    nativeResults[index],
                    referenceResults[index],
                  ),
                ).every((matches) => matches);
            if (!preservesReferenceResults) {
              debugPrint(
                'LibraryProvider: el motor nativo no coincide con el '
                'filtrado Dart; se conserva el resultado de referencia.',
              );
              return;
            }
            _searchResults = nativeResults;
          })
          .catchError((Object error, StackTrace stackTrace) {
            _reportSearchFailure('search', error, stackTrace);
          }),
    );
  }

  List<Song> _filterSongs(List<Song> songs, String query) {
    if (query.isEmpty) return songs;
    final normalizedQuery = query.toLowerCase();
    return songs
        .where(
          (song) =>
              song.title.toLowerCase().contains(normalizedQuery) ||
              song.artist.toLowerCase().contains(normalizedQuery) ||
              song.album.toLowerCase().contains(normalizedQuery),
        )
        .toList();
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
