import 'dart:async';

import 'package:flutter/foundation.dart';

import '../domain/entities/song.dart';
import 'library_search_ffi_stub.dart'
    if (dart.library.ffi) 'library_search_ffi.dart' as native_search;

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
  List<_SearchRecord> _records = const [];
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
    _records = songs
        .map(
          (song) => _SearchRecord(
            id: song.id,
            title: song.title.toLowerCase(),
            artist: song.artist.toLowerCase(),
            album: song.album.toLowerCase(),
          ),
        )
        .toList(growable: false);
    stopwatch.stop();
    _lastIndexDuration = stopwatch.elapsed;
  }

  @override
  Future<List<String>> searchIds(String query) async {
    if (_closed) throw StateError('The search engine is closed.');
    final stopwatch = Stopwatch()..start();
    final normalizedQuery = query.toLowerCase();
    final matches = _records
        .where(
          (record) =>
              normalizedQuery.isEmpty ||
              record.title.contains(normalizedQuery) ||
              record.artist.contains(normalizedQuery) ||
              record.album.contains(normalizedQuery),
        )
        .map((record) => record.id)
        .toList(growable: false);
    stopwatch.stop();
    _lastSearchDuration = stopwatch.elapsed;
    return matches;
  }

  @override
  Future<void> close() async {
    _closed = true;
    _records = const [];
  }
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

  Future<void> initialize() => _serialize(_ensureInitialized);

  Future<void> updateIndex(List<Song> songs) {
    final snapshot = List<Song>.unmodifiable(songs);
    return _serialize(() async {
      _ensureOpen();
      await _ensureInitialized();
      _indexedSongs = snapshot;
      try {
        await _activeEngine!.updateIndex(snapshot);
      } catch (error, stackTrace) {
        if (_activeEngine == _fallbackEngine) rethrow;
        await _useFallback(
          'actualizar el índice',
          error,
          stackTrace,
        );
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

  Future<void> close() => _serialize(() async {
    if (_closed) return;
    _closed = true;
    final activeEngine = _activeEngine;
    _activeEngine = null;
    if (activeEngine != null) await activeEngine.close();
    if (_fallbackInitialized && !identical(activeEngine, _fallbackEngine)) {
      await _fallbackEngine.close();
    }
  });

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

  Future<void> _initializeFallback() async {
    if (_fallbackInitialized) return;
    await _fallbackEngine.initialize();
    _fallbackInitialized = true;
  }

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
    if (previousEngine != null &&
        !identical(previousEngine, _fallbackEngine)) {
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

class _SearchRecord {
  const _SearchRecord({
    required this.id,
    required this.title,
    required this.artist,
    required this.album,
  });

  final String id;
  final String title;
  final String artist;
  final String album;
}
