import 'dart:async';

import 'package:flutter/foundation.dart';

import '../domain/entities/song.dart';
import 'library_catalog_shadow.dart';
import 'library_search_ffi_stub.dart'
    if (dart.library.ffi) 'library_search_ffi.dart'
    as native_search;

abstract class LibrarySearchEngine {
  Future<void> initialize();
  Future<void> updateIndex(List<Song> songs);
  Future<List<String>> searchIds(String query);
  Future<void> close();

  Duration? get lastIndexOperationDuration => null;
  Duration? get lastSearchOperationDuration => null;
  Duration? get lastFfiCallDuration => null;
}

class DartLibrarySearchEngine extends LibrarySearchEngine {
  List<Song> _songs = const [];
  bool _closed = false;
  Duration? _lastIndexDuration;
  Duration? _lastSearchDuration;

  @override
  Duration? get lastIndexOperationDuration => _lastIndexDuration;

  @override
  Duration? get lastSearchOperationDuration => _lastSearchDuration;

  @override
  Future<void> initialize() async {
    if (_closed) throw StateError('The search engine is closed.');
  }

  @override
  Future<void> updateIndex(List<Song> songs) async {
    if (_closed) throw StateError('The search engine is closed.');
    final stopwatch = Stopwatch()..start();
    _songs = songs;
    stopwatch.stop();
    _lastIndexDuration = stopwatch.elapsed;
  }

  @override
  Future<List<String>> searchIds(String query) async {
    if (_closed) throw StateError('The search engine is closed.');
    final stopwatch = Stopwatch()..start();
    final normalizedQuery = query.toLowerCase();
    final matches = _songs
        .where(
          (song) =>
              normalizedQuery.isEmpty ||
              song.title.toLowerCase().contains(normalizedQuery) ||
              song.artist.toLowerCase().contains(normalizedQuery) ||
              song.album.toLowerCase().contains(normalizedQuery),
        )
        .map((song) => song.id)
        .toList(growable: false);
    stopwatch.stop();
    _lastSearchDuration = stopwatch.elapsed;
    return matches;
  }

  @override
  Future<void> close() async {
    _closed = true;
    _songs = const [];
  }
}

class _CatalogSyncRequest {
  _CatalogSyncRequest({required this.revision, required this.tracks})
    : completer = Completer<CatalogSyncOutcome>();

  final int revision;
  final List<CatalogTrack> tracks;
  final Completer<CatalogSyncOutcome> completer;
}

class LibrarySearchService {
  LibrarySearchService({
    LibrarySearchEngine? nativeEngine,
    LibrarySearchEngine? fallbackEngine,
  }) : _nativeEngine = nativeEngine,
       _fallbackEngine = fallbackEngine ?? DartLibrarySearchEngine();

  factory LibrarySearchService.forCurrentPlatform() {
    final isSupportedNativePlatform =
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.macOS);
    return LibrarySearchService(
      nativeEngine: isSupportedNativePlatform
          ? native_search.createNativeLibrarySearchEngine()
          : null,
    );
  }

  final LibrarySearchEngine? _nativeEngine;
  final LibrarySearchEngine _fallbackEngine;
  LibrarySearchEngine? _activeEngine;
  Future<void> _operationQueue = Future<void>.value();
  List<Song> _indexedSongs = const [];
  bool _initialized = false;
  bool _fallbackInitialized = false;
  bool _closed = false;
  bool _resourcesClosed = false;
  int _catalogSyncRevision = 0;
  _CatalogSyncRequest? _activeCatalogSync;
  _CatalogSyncRequest? _pendingCatalogSync;
  Future<void>? _closeFuture;

  bool get supportsShadowCatalog => _nativeEngine is LibraryCatalogShadowEngine;

  Future<void> initialize() => _serialize(_ensureInitialized);

  Future<CatalogSyncOutcome> synchronizeShadowCatalog(
    List<CatalogTrack> tracks,
  ) {
    if (_closed) {
      return Future<CatalogSyncOutcome>.error(
        StateError('The search service is closed.'),
      );
    }
    final request = _CatalogSyncRequest(
      revision: ++_catalogSyncRevision,
      tracks: List<CatalogTrack>.unmodifiable(tracks),
    );
    if (_activeCatalogSync == null) {
      _startCatalogSync(request);
    } else {
      final superseded = _pendingCatalogSync;
      if (superseded != null && !superseded.completer.isCompleted) {
        superseded.completer.completeError(
          StateError(
            'The catalog snapshot was superseded by a newer snapshot.',
          ),
        );
      }
      _pendingCatalogSync = request;
    }
    return request.completer.future;
  }

  Future<int> shadowCatalogCount() =>
      _runCatalog((engine) => engine.getCatalogTrackCount());

  Future<List<CatalogTrackEntry>> shadowCatalogTracks() =>
      _runCatalog((engine) => engine.getAllCatalogTracks());

  Future<CatalogTrackEntry?> resolveShadowCatalogSource(
    CatalogSourceId sourceId,
  ) => _runCatalog((engine) => engine.getCatalogTrackBySource(sourceId));

  Future<void> updateIndex(List<Song> songs) {
    return _serialize(() async {
      _ensureOpen();
      await _ensureInitialized();
      _indexedSongs = songs;
      try {
        await _activeEngine!.updateIndex(songs);
      } catch (error, stackTrace) {
        if (_activeEngine == _fallbackEngine) rethrow;
        await _useFallback('actualizar el índice', error, stackTrace);
      }
    });
  }

  Future<List<String>> searchIds(String query) => _serialize(() async {
    _ensureOpen();
    await _ensureInitialized();
    try {
      return await _activeEngine!.searchIds(query);
    } catch (error, stackTrace) {
      if (_activeEngine == _fallbackEngine) rethrow;
      await _useFallback('buscar canciones', error, stackTrace);
      return _fallbackEngine.searchIds(query);
    }
  });

  Future<void> close() {
    _closed = true;
    return _closeFuture ??= _serialize(() async {
      if (_resourcesClosed) return;
      _resourcesClosed = true;
      final pending = _pendingCatalogSync;
      _pendingCatalogSync = null;
      if (pending != null && !pending.completer.isCompleted) {
        pending.completer.completeError(
          StateError(
            'The search service was closed with a pending catalog sync.',
          ),
        );
      }
      final activeEngine = _activeEngine;
      _activeEngine = null;
      Object? closeError;
      StackTrace? closeStackTrace;
      if (activeEngine != null) {
        try {
          await activeEngine.close();
        } catch (error, stackTrace) {
          closeError = error;
          closeStackTrace = stackTrace;
        }
      }
      if (_fallbackInitialized && !identical(activeEngine, _fallbackEngine)) {
        try {
          await _fallbackEngine.close();
        } catch (error, stackTrace) {
          closeError ??= error;
          closeStackTrace ??= stackTrace;
        }
      }
      if (closeError != null) {
        Error.throwWithStackTrace(closeError, closeStackTrace!);
      }
    });
  }

  Future<void> _ensureInitialized() async {
    _ensureOpen();
    if (_initialized) return;

    final nativeEngine = _nativeEngine;
    if (nativeEngine == null) {
      await _initializeFallback();
      _activeEngine = _fallbackEngine;
    } else {
      try {
        await nativeEngine.initialize();
        _activeEngine = nativeEngine;
      } catch (error, stackTrace) {
        await _useFallback('inicializar el motor Rust', error, stackTrace);
      }
    }
    _initialized = true;
  }

  void _startCatalogSync(_CatalogSyncRequest request) {
    _activeCatalogSync = request;
    unawaited(
      _runCatalog(
            (engine) =>
                engine.synchronizeCatalog(request.revision, request.tracks),
          )
          .then<void>((result) {
            if (!request.completer.isCompleted) {
              request.completer.complete(result);
            }
          })
          .catchError((Object error, StackTrace stackTrace) {
            if (!request.completer.isCompleted) {
              request.completer.completeError(error, stackTrace);
            }
          })
          .whenComplete(() {
            if (!identical(_activeCatalogSync, request)) return;
            _activeCatalogSync = null;
            final pending = _pendingCatalogSync;
            _pendingCatalogSync = null;
            if (pending != null && !_closed) {
              _startCatalogSync(pending);
            } else if (pending != null && !pending.completer.isCompleted) {
              pending.completer.completeError(
                StateError(
                  'The search service was closed with a pending catalog sync.',
                ),
              );
            }
          }),
    );
  }

  Future<void> _initializeFallback() async {
    if (_fallbackInitialized) return;
    await _fallbackEngine.initialize();
    _fallbackInitialized = true;
  }

  Future<T> _runCatalog<T>(
    Future<T> Function(LibraryCatalogShadowEngine engine) operation,
  ) => _serialize(() async {
    _ensureOpen();
    await _ensureInitialized();
    final engine = _nativeEngine;
    if (engine case final LibraryCatalogShadowEngine catalogEngine) {
      await catalogEngine.initializeCatalog();
      return operation(catalogEngine);
    }
    throw StateError('The native engine does not support a shadow catalog.');
  });

  Future<void> _useFallback(
    String operation,
    Object error,
    StackTrace stackTrace,
  ) async {
    debugPrint(
      'LibrarySearchService: falló $operation en el motor nativo; '
      'se usará Dart. Error: $error\n$stackTrace',
    );
    final previousEngine = _activeEngine ?? _nativeEngine;
    _activeEngine = _fallbackEngine;
    await _initializeFallback();
    await _fallbackEngine.updateIndex(_indexedSongs);
    if (previousEngine != null && !identical(previousEngine, _fallbackEngine)) {
      try {
        await previousEngine.close();
      } catch (closeError, closeStackTrace) {
        debugPrint(
          'LibrarySearchService: no se pudo liberar el motor nativo: '
          '$closeError\n$closeStackTrace',
        );
      }
    }
  }

  void _ensureOpen() {
    if (_closed) throw StateError('The search service is closed.');
  }

  Future<T> _serialize<T>(Future<T> Function() operation) {
    final completer = Completer<T>();
    _operationQueue = _operationQueue.then((_) async {
      try {
        completer.complete(await operation());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }
}
