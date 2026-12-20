import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../domain/entities/song.dart';
import 'library_catalog_shadow.dart';
import 'library_search_service.dart';

const int _callbackFailed = 5;
const int _catalogSyncResultDeliveryFailed = 11;

LibrarySearchEngine createNativeLibrarySearchEngine({String? libraryPath}) =>
    FfiLibrarySearchEngine(libraryPath: libraryPath);

typedef _CopyIntoBufferNative = Int32 Function(Pointer<Uint8>, IntPtr);
typedef _CopyOutBytesNative = Int32 Function(Pointer<Uint8>, IntPtr);
typedef _ReturnHandleNative = Int32 Function(Uint64);
typedef _CatalogInsertNative =
    Int32 Function(
      Uint64,
      IntPtr,
      Pointer<NativeFunction<_CopyIntoBufferNative>>,
      Pointer<NativeFunction<_CopyOutBytesNative>>,
    );
typedef _CatalogInsertDart =
    int Function(
      int,
      int,
      Pointer<NativeFunction<_CopyIntoBufferNative>>,
      Pointer<NativeFunction<_CopyOutBytesNative>>,
    );
typedef _CatalogUpdateNative =
    Int32 Function(
      Uint64,
      Uint64,
      IntPtr,
      Pointer<NativeFunction<_CopyIntoBufferNative>>,
    );
typedef _CatalogUpdateDart =
    int Function(int, int, int, Pointer<NativeFunction<_CopyIntoBufferNative>>);
typedef _CatalogTrackNative =
    Int32 Function(
      Uint64,
      Uint64,
      Pointer<NativeFunction<_CopyOutBytesNative>>,
    );
typedef _CatalogTrackDart =
    int Function(int, int, Pointer<NativeFunction<_CopyOutBytesNative>>);
typedef _CatalogOutputNative =
    Int32 Function(Uint64, Pointer<NativeFunction<_CopyOutBytesNative>>);
typedef _CatalogOutputDart =
    int Function(int, Pointer<NativeFunction<_CopyOutBytesNative>>);
typedef _CatalogResolveNative =
    Int32 Function(
      Uint64,
      Uint32,
      IntPtr,
      Pointer<NativeFunction<_CopyIntoBufferNative>>,
      Pointer<NativeFunction<_CopyOutBytesNative>>,
    );
typedef _CatalogResolveDart =
    int Function(
      int,
      int,
      int,
      Pointer<NativeFunction<_CopyIntoBufferNative>>,
      Pointer<NativeFunction<_CopyOutBytesNative>>,
    );
typedef _CatalogSynchronizeNative =
    Int32 Function(
      Uint64,
      Uint64,
      IntPtr,
      Pointer<NativeFunction<_CopyIntoBufferNative>>,
      Pointer<NativeFunction<_CopyOutBytesNative>>,
    );
typedef _CatalogSynchronizeDart =
    int Function(
      int,
      int,
      int,
      Pointer<NativeFunction<_CopyIntoBufferNative>>,
      Pointer<NativeFunction<_CopyOutBytesNative>>,
    );

class FfiLibrarySearchEngine extends LibrarySearchEngine
    implements LibraryCatalogShadowEngine {
  FfiLibrarySearchEngine({
    this.libraryPath,
    @visibleForTesting this.failCatalogResultCallbackForTesting = false,
    @visibleForTesting this.terminateWorkerAfterCatalogSyncForTesting = false,
  });

  final String? libraryPath;
  @visibleForTesting
  final bool failCatalogResultCallbackForTesting;
  @visibleForTesting
  final bool terminateWorkerAfterCatalogSyncForTesting;
  final ReceivePort _responses = ReceivePort();
  final Map<int, Completer<Object?>> _pending = {};
  final Map<int, String> _pendingOperations = {};
  final Map<int, int> _pendingCatalogRevisions = {};
  Isolate? _isolate;
  SendPort? _commands;
  StreamSubscription<dynamic>? _responseSubscription;
  Completer<SendPort>? _readyCompleter;
  Completer<void>? _isolateExitCompleter;
  Future<void>? _initialization;
  Future<void>? _closeFuture;
  _RustSearchBindings? _cleanupBindings;
  int? _ownerId;
  bool _responsesClosed = false;
  bool _catalogInitialized = false;
  bool _ownerCleanupStarted = false;
  Object? _ownerCleanupError;
  StackTrace? _ownerCleanupStackTrace;
  int _nextRequestId = 0;
  bool _closed = false;
  Duration? _lastIndexDuration;
  Duration? _lastSearchDuration;
  Duration? _lastFfiCallDuration;

  @override
  Duration? get lastIndexOperationDuration => _lastIndexDuration;

  @override
  Duration? get lastSearchOperationDuration => _lastSearchDuration;

  @override
  Duration? get lastFfiCallDuration => _lastFfiCallDuration;

  @visibleForTesting
  int? get ownerIdForTesting => _ownerId;

  @visibleForTesting
  Future<void> terminateWorkerUnexpectedlyForTesting() async {
    final isolate = _isolate;
    if (isolate == null) return;
    isolate.kill(priority: Isolate.immediate);
    await _isolateExitCompleter!.future;
  }

  @override
  Future<void> initialize() async {
    _ensureOpen();
    if (_commands != null) return;
    final initialization = _initialization;
    if (initialization != null) return initialization;

    final pendingInitialization = _initialize();
    _initialization = pendingInitialization;
    return pendingInitialization;
  }

  Future<void> _initialize() async {
    final ready = Completer<SendPort>();
    _readyCompleter = ready;
    _isolateExitCompleter = Completer<void>();
    final readyFuture = ready.future.timeout(const Duration(seconds: 15));
    unawaited(
      readyFuture.then<void>((_) {}, onError: (Object _, StackTrace __) {}),
    );
    _responseSubscription ??= _responses.listen(
      _handleResponse,
      onError: (Object error, StackTrace stackTrace) {
        _handleResponse(<Object?>[error, stackTrace]);
      },
    );

    try {
      try {
        _cleanupBindings = _RustSearchBindings.open(libraryPath);
      } catch (error) {
        throw LibrarySearchFfiException(
          'Could not open the Rust search library: $error',
        );
      }
      _ownerId = _cleanupBindings!.createOwner();
      _isolate = await Isolate.spawn(
        _librarySearchWorker,
        <String, Object?>{
          'replyTo': _responses.sendPort,
          'libraryPath': libraryPath,
          'ownerId': _ownerId,
          'failCatalogResultCallbackForTesting':
              failCatalogResultCallbackForTesting,
          'terminateWorkerAfterCatalogSyncForTesting':
              terminateWorkerAfterCatalogSyncForTesting,
        },
        onError: _responses.sendPort,
        onExit: _responses.sendPort,
        errorsAreFatal: true,
      );
      if (_closed) {
        final isolate = _isolate;
        if (isolate != null) {
          isolate.kill(priority: Isolate.immediate);
          await _isolateExitCompleter!.future;
        }
        _isolate = null;
        throw const LibrarySearchFfiException('The FFI engine was closed.');
      }
      _commands = await readyFuture;
      await _request('initialize');
    } catch (error, stackTrace) {
      _closed = true;
      try {
        final isolate = _isolate;
        if (isolate != null) {
          isolate.kill(priority: Isolate.immediate);
          await _isolateExitCompleter!.future;
        } else if (_ownerId != null) {
          _destroyNativeOwnerResources();
        }
      } catch (cleanupError, cleanupStackTrace) {
        _ownerCleanupError ??= cleanupError;
        _ownerCleanupStackTrace ??= cleanupStackTrace;
      } finally {
        _isolate = null;
        _commands = null;
        _closeResponses();
      }
      if (_ownerCleanupError != null) {
        Error.throwWithStackTrace(
          _ownerCleanupError!,
          _ownerCleanupStackTrace!,
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  @override
  Future<void> updateIndex(List<Song> songs) async {
    _ensureReady();
    await _request('update', songs);
  }

  @override
  Future<List<String>> searchIds(String query) async {
    _ensureReady();
    final result = await _request('search', utf8.encode(query));
    if (result is! List) {
      throw const LibrarySearchFfiException(
        'The FFI isolate returned an invalid search result.',
      );
    }
    return result.cast<String>();
  }

  @override
  Future<void> initializeCatalog() async {
    _ensureReady();
    if (_catalogInitialized) return;
    await _request('catalogInitialize');
    _catalogInitialized = true;
  }

  @override
  Future<int> insertCatalogTrack(CatalogTrack track) async {
    await initializeCatalog();
    final result = await _request('catalogInsert', _encodeCatalogTrack(track));
    if (result is! int || result <= 0) {
      throw const LibrarySearchFfiException(
        'Rust returned an invalid catalog track ID.',
      );
    }
    return result;
  }

  @override
  Future<void> updateCatalogTrack(int trackId, CatalogTrack track) async {
    await initializeCatalog();
    await _request('catalogUpdate', <Object?>[
      trackId,
      _encodeCatalogTrack(track),
    ]);
  }

  @override
  Future<void> removeCatalogTrack(int trackId) async {
    await initializeCatalog();
    await _request('catalogRemove', trackId);
  }

  @override
  Future<CatalogTrackEntry> getCatalogTrack(int trackId) async {
    await initializeCatalog();
    final result = await _request('catalogGet', trackId);
    if (result is! Uint8List) {
      throw const LibrarySearchFfiException(
        'Rust returned an invalid catalog track.',
      );
    }
    return _decodeCatalogTrack(result);
  }

  @override
  Future<CatalogTrackEntry?> getCatalogTrackBySource(
    CatalogSourceId sourceId,
  ) async {
    await initializeCatalog();
    Object? result;
    try {
      result = await _request('catalogResolve', <Object?>[
        sourceId.kind.nativeValue,
        utf8.encode(sourceId.value),
      ]);
    } on LibrarySearchFfiException catch (error) {
      if (error.toString().contains('source identity is ambiguous')) {
        throw CatalogAmbiguousSourceException(sourceId);
      }
      rethrow;
    }
    if (result == null) return null;
    if (result is! int || result <= 0) {
      throw const LibrarySearchFfiException(
        'Rust returned an invalid source identity result.',
      );
    }
    return getCatalogTrack(result);
  }

  @override
  Future<List<CatalogTrackEntry>> getAllCatalogTracks() async {
    await initializeCatalog();
    final result = await _request('catalogGetAll');
    if (result is! Uint8List) {
      throw const LibrarySearchFfiException(
        'Rust returned an invalid catalog snapshot.',
      );
    }
    return _decodeCatalogTracks(result);
  }

  @override
  Future<int> getCatalogTrackCount() async {
    await initializeCatalog();
    final result = await _request('catalogCount');
    if (result is! int || result < 0) {
      throw const LibrarySearchFfiException(
        'Rust returned an invalid catalog count.',
      );
    }
    return result;
  }

  @override
  Future<void> clearCatalog() async {
    await initializeCatalog();
    await _request('catalogClear');
  }

  @override
  Future<CatalogSyncOutcome> synchronizeCatalog(
    int revision,
    List<CatalogTrack> tracks,
  ) async {
    _ensureOpen();
    Uint8List snapshot;
    try {
      snapshot = _encodeCatalogTracks(tracks);
    } catch (error) {
      return CatalogSyncNotApplied(
        revision: revision,
        statusCode: -1,
        message: 'Could not encode the catalog snapshot: $error',
      );
    }
    try {
      await initializeCatalog();
    } catch (error) {
      return CatalogSyncNotApplied(
        revision: revision,
        statusCode: -1,
        message: 'Could not initialize the catalog: $error',
      );
    }
    final result = await _request('catalogSynchronize', <Object?>[
      revision,
      snapshot,
    ]);
    if (result case CatalogSyncOutcomeUnknown()) return result;
    if (result is! Map) {
      throw const LibrarySearchFfiException(
        'Rust returned an invalid catalog synchronization result.',
      );
    }
    return switch (result['kind']) {
      'applied'
          when result['revision'] is int &&
              result['inserted'] is int &&
              result['updated'] is int &&
              result['removed'] is int =>
        CatalogSyncResult(
          revision: result['revision']! as int,
          inserted: result['inserted']! as int,
          updated: result['updated']! as int,
          removed: result['removed']! as int,
        ),
      'deliveryFailed' when result['revision'] is int =>
        CatalogSyncResultDeliveryFailure(revision: result['revision']! as int),
      'notApplied'
          when result['revision'] is int &&
              result['statusCode'] is int &&
              result['message'] is String =>
        CatalogSyncNotApplied(
          revision: result['revision']! as int,
          statusCode: result['statusCode']! as int,
          message: result['message']! as String,
        ),
      _ => throw const LibrarySearchFfiException(
        'Rust returned an invalid catalog synchronization outcome.',
      ),
    };
  }

  @override
  Future<void> close() => _closeFuture ??= _close();

  Future<void> _close() async {
    _closed = true;
    final closedError = const LibrarySearchFfiException(
      'The FFI isolate was closed.',
    );
    final ready = _readyCompleter;
    if (ready != null &&
        !ready.isCompleted &&
        _commands == null &&
        _isolate != null) {
      ready.completeError(closedError);
    }

    final commands = _commands;
    final initialization = _initialization;
    Object? closeError;
    StackTrace? closeStackTrace;
    try {
      if (commands != null) {
        await _request('close');
      } else if (initialization != null) {
        await initialization.then<void>(
          (_) {},
          onError: (Object _, StackTrace __) {},
        );
      }
    } catch (error, stackTrace) {
      closeError = error;
      closeStackTrace = stackTrace;
    } finally {
      final isolate = _isolate;
      if (isolate != null) {
        isolate.kill(priority: Isolate.immediate);
        await _isolateExitCompleter!.future;
      }
      _isolate = null;
      _commands = null;
      _closeResponses();
      _failPending(closedError);
    }
    if (closeError != null) {
      Error.throwWithStackTrace(closeError, closeStackTrace!);
    }
    final cleanupError = _ownerCleanupError;
    if (cleanupError != null) {
      Error.throwWithStackTrace(cleanupError, _ownerCleanupStackTrace!);
    }
  }

  void _handleResponse(dynamic message) {
    if (message == null) {
      final ready = _readyCompleter;
      if (ready != null && !ready.isCompleted) {
        ready.completeError(
          const LibrarySearchFfiException(
            'The FFI isolate exited before becoming ready.',
          ),
        );
      }
      _closed = true;
      _commands = null;
      _isolate = null;
      try {
        _destroyNativeOwnerResources();
      } catch (error, stackTrace) {
        _ownerCleanupError = error;
        _ownerCleanupStackTrace = stackTrace;
      } finally {
        _failPending(
          _ownerCleanupError ??
              const LibrarySearchFfiException(
                'The FFI isolate exited unexpectedly.',
              ),
          isolateExited: true,
        );
        final exited = _isolateExitCompleter;
        if (exited != null && !exited.isCompleted) exited.complete();
        _closeResponses();
      }
      return;
    }
    if (message is SendPort) {
      _commands = message;
      final ready = _readyCompleter;
      if (ready != null && !ready.isCompleted) ready.complete(message);
      return;
    }
    if (message is List && message.isNotEmpty && message.first is! int) {
      final ready = _readyCompleter;
      final error = LibrarySearchFfiException(message.join('\n'));
      if (ready != null && !ready.isCompleted) ready.completeError(error);
      _closed = true;
      _commands = null;
      _failPending(error, isolateExited: true);
      return;
    }
    if (message is! List || message.length != 2) return;
    final id = message[0] as int;
    final completer = _pending.remove(id);
    final operation = _pendingOperations.remove(id);
    final revision = _pendingCatalogRevisions.remove(id);
    if (completer == null) return;
    final outcome = message[1];
    if (outcome is Map && outcome['ok'] == true) {
      final indexMicros = outcome['indexMicros'];
      final searchMicros = outcome['searchMicros'];
      final ffiMicros = outcome['ffiMicros'];
      if (indexMicros is int) {
        _lastIndexDuration = Duration(microseconds: indexMicros);
      }
      if (searchMicros is int) {
        _lastSearchDuration = Duration(microseconds: searchMicros);
      }
      if (ffiMicros is int) {
        _lastFfiCallDuration = Duration(microseconds: ffiMicros);
      }
      completer.complete(outcome['value']);
    } else if (operation == 'catalogSynchronize') {
      completer.complete(
        CatalogSyncOutcomeUnknown(
          revision: revision ?? 0,
          message: outcome is Map
              ? outcome['error']?.toString() ?? 'Malformed worker response.'
              : 'Malformed response from the FFI isolate.',
        ),
      );
    } else {
      completer.completeError(
        LibrarySearchFfiException(
          outcome is Map
              ? outcome['error']?.toString() ?? 'Unknown FFI failure'
              : 'Malformed response from the FFI isolate',
        ),
      );
    }
  }

  void _failPending(Object error, {bool isolateExited = false}) {
    for (final entry in _pending.entries) {
      final completer = entry.value;
      if (completer.isCompleted) continue;
      if (isolateExited &&
          _pendingOperations[entry.key] == 'catalogSynchronize') {
        completer.complete(
          CatalogSyncOutcomeUnknown(
            revision: _pendingCatalogRevisions[entry.key] ?? 0,
            message: error.toString(),
          ),
        );
      } else {
        completer.completeError(error);
      }
    }
    _pending.clear();
    _pendingOperations.clear();
    _pendingCatalogRevisions.clear();
  }

  void _destroyNativeOwnerResources() {
    if (_ownerCleanupStarted) return;
    final ownerId = _ownerId;
    if (ownerId == null) return;
    _ownerCleanupStarted = true;
    _ownerId = null;
    final bindings = _cleanupBindings;
    _cleanupBindings = null;
    (bindings ?? _RustSearchBindings.open(libraryPath)).destroyOwner(ownerId);
  }

  void _closeResponses() {
    if (_responsesClosed) return;
    _responsesClosed = true;
    final subscription = _responseSubscription;
    _responseSubscription = null;
    if (subscription != null) unawaited(subscription.cancel());
    _responses.close();
  }

  Future<Object?> _request(String operation, [Object? payload]) {
    final commands = _commands;
    if (commands == null) {
      return Future<Object?>.error(
        const LibrarySearchFfiException('The FFI isolate is not initialized.'),
      );
    }
    final id = _nextRequestId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    _pendingOperations[id] = operation;
    if (operation == 'catalogSynchronize' &&
        payload is List &&
        payload.isNotEmpty &&
        payload.first is int) {
      _pendingCatalogRevisions[id] = payload.first as int;
    }
    commands.send(<Object?>[id, operation, payload]);
    return completer.future;
  }

  void _ensureReady() {
    _ensureOpen();
    if (_commands == null) {
      throw const LibrarySearchFfiException('The FFI isolate is not ready.');
    }
  }

  void _ensureOpen() {
    if (_closed) throw StateError('The FFI search engine is closed.');
  }
}

class LibrarySearchFfiException implements Exception {
  const LibrarySearchFfiException(this.message);

  final String message;

  @override
  String toString() => 'LibrarySearchFfiException: $message';
}

Uint8List _encodeSongs(List<Song> songs) {
  if (songs.length > 1000000) {
    throw ArgumentError.value(songs.length, 'songs', 'Too many songs.');
  }
  final builder = BytesBuilder(copy: false);
  final count = ByteData(4)..setUint32(0, songs.length, Endian.little);
  builder.add(count.buffer.asUint8List());
  for (final song in songs) {
    for (final value in [song.id, song.title, song.artist, song.album]) {
      final bytes = utf8.encode(value);
      if (bytes.length > 16 * 1024 * 1024) {
        throw ArgumentError.value(value, 'song field', 'Field is too large.');
      }
      final length = ByteData(4)..setUint32(0, bytes.length, Endian.little);
      builder
        ..add(length.buffer.asUint8List())
        ..add(bytes);
    }
  }
  final result = builder.takeBytes();
  if (result.length > 256 * 1024 * 1024) {
    throw ArgumentError.value(
      result.length,
      'songs',
      'The encoded library is too large.',
    );
  }
  return result;
}

Uint8List _encodeCatalogTrack(CatalogTrack track) {
  final builder = BytesBuilder(copy: false);
  void addString(String value) {
    final bytes = utf8.encode(value);
    if (bytes.length > 16 * 1024 * 1024) {
      throw ArgumentError.value(value, 'catalog field', 'Field is too large.');
    }
    final length = ByteData(4)..setUint32(0, bytes.length, Endian.little);
    builder
      ..add(length.buffer.asUint8List())
      ..add(bytes);
  }

  void addSourceId(CatalogSourceId sourceId) {
    final kind = ByteData(4)
      ..setUint32(0, sourceId.kind.nativeValue, Endian.little);
    builder.add(kind.buffer.asUint8List());
    addString(sourceId.value);
  }

  addSourceId(track.sourceId);
  final aliasCount = ByteData(4)
    ..setUint32(0, track.aliases.length, Endian.little);
  builder.add(aliasCount.buffer.asUint8List());
  for (final alias in track.aliases) {
    addSourceId(alias);
  }
  for (final value in [
    track.title,
    track.artist,
    track.album,
    track.fileReference,
  ]) {
    addString(value);
  }
  final duration = ByteData(8)
    ..setInt64(0, track.durationMilliseconds, Endian.little);
  final trackNumber = ByteData(8)
    ..setInt64(0, track.trackNumber, Endian.little);
  builder
    ..add(duration.buffer.asUint8List())
    ..add(trackNumber.buffer.asUint8List());
  final artwork = track.artworkReference;
  builder.addByte(artwork == null ? 0 : 1);
  if (artwork != null) addString(artwork);
  final dateAdded = track.dateAdded?.millisecondsSinceEpoch;
  builder.addByte(dateAdded == null ? 0 : 1);
  if (dateAdded != null) {
    final date = ByteData(8)..setInt64(0, dateAdded, Endian.little);
    builder.add(date.buffer.asUint8List());
  }
  final bytes = builder.takeBytes();
  if (bytes.length > 256 * 1024 * 1024) {
    throw ArgumentError.value(
      bytes.length,
      'track',
      'The encoded catalog track is too large.',
    );
  }
  return bytes;
}

Uint8List _encodeCatalogTracks(List<CatalogTrack> tracks) {
  if (tracks.length > 1000000) {
    throw ArgumentError.value(tracks.length, 'tracks', 'Too many tracks.');
  }
  final builder = BytesBuilder(copy: false);
  final count = ByteData(4)..setUint32(0, tracks.length, Endian.little);
  builder.add(count.buffer.asUint8List());
  for (final track in tracks) {
    final bytes = _encodeCatalogTrack(track);
    final length = ByteData(4)..setUint32(0, bytes.length, Endian.little);
    builder
      ..add(length.buffer.asUint8List())
      ..add(bytes);
  }
  final bytes = builder.takeBytes();
  if (bytes.length > 256 * 1024 * 1024) {
    throw ArgumentError.value(
      bytes.length,
      'tracks',
      'The encoded catalog is too large.',
    );
  }
  return bytes;
}

CatalogTrackEntry _decodeCatalogTrack(Uint8List bytes) {
  final reader = _CatalogReader(bytes);
  final trackId = reader.readUint64();
  final sourceId = reader.readSourceId();
  final aliasCount = reader.readUint32();
  if (aliasCount > 1000000) {
    throw const FormatException('Rust returned too many catalog aliases.');
  }
  final aliases = List<CatalogSourceId>.generate(
    aliasCount,
    (_) => reader.readSourceId(),
    growable: false,
  );
  final title = reader.readString();
  final artist = reader.readString();
  final album = reader.readString();
  final fileReference = reader.readString();
  final durationMilliseconds = reader.readInt64();
  final trackNumber = reader.readInt64();
  final artworkReference = reader.readOptionalString();
  final dateAddedMilliseconds = reader.readOptionalInt64();
  reader.ensureFinished();
  return CatalogTrackEntry(
    trackId: trackId,
    track: CatalogTrack(
      sourceId: sourceId,
      aliases: aliases,
      title: title,
      artist: artist,
      album: album,
      fileReference: fileReference,
      durationMilliseconds: durationMilliseconds,
      trackNumber: trackNumber,
      artworkReference: artworkReference,
      dateAdded: dateAddedMilliseconds == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(dateAddedMilliseconds),
    ),
  );
}

List<CatalogTrackEntry> _decodeCatalogTracks(Uint8List bytes) {
  final reader = _CatalogReader(bytes);
  final count = reader.readUint32();
  if (count > 1000000) {
    throw const FormatException('Rust returned too many catalog tracks.');
  }
  final tracks = <CatalogTrackEntry>[];
  for (var index = 0; index < count; index++) {
    final record = reader.readBytes(reader.readUint32());
    tracks.add(_decodeCatalogTrack(record));
  }
  reader.ensureFinished();
  return tracks;
}

class _CatalogReader {
  _CatalogReader(this.bytes);

  final Uint8List bytes;
  int _offset = 0;

  int readUint32() {
    final data = ByteData.sublistView(_readBytes(4));
    return data.getUint32(0, Endian.little);
  }

  int readUint64() {
    final data = ByteData.sublistView(_readBytes(8));
    return data.getUint64(0, Endian.little);
  }

  int readInt64() {
    final data = ByteData.sublistView(_readBytes(8));
    return data.getInt64(0, Endian.little);
  }

  String readString() => utf8.decode(readBytes(readUint32()));

  CatalogSourceId readSourceId() => CatalogSourceId(
    kind: CatalogSourceKind.fromNativeValue(readUint32()),
    value: readString(),
  );

  String? readOptionalString() {
    final present = readByte();
    return switch (present) {
      0 => null,
      1 => readString(),
      _ => throw const FormatException('Invalid optional-string flag.'),
    };
  }

  int? readOptionalInt64() {
    final present = readByte();
    return switch (present) {
      0 => null,
      1 => readInt64(),
      _ => throw const FormatException('Invalid optional-integer flag.'),
    };
  }

  int readByte() => _readBytes(1).single;

  Uint8List readBytes(int length) => _readBytes(length);

  Uint8List _readBytes(int length) {
    if (length < 0 || _offset + length > bytes.length) {
      throw const FormatException('Rust returned truncated catalog data.');
    }
    final result = Uint8List.sublistView(bytes, _offset, _offset + length);
    _offset += length;
    return result;
  }

  void ensureFinished() {
    if (_offset != bytes.length) {
      throw const FormatException('Rust returned trailing catalog data.');
    }
  }
}

void _librarySearchWorker(Map<String, Object?> configuration) {
  final replyTo = configuration['replyTo']! as SendPort;
  final commands = ReceivePort();
  final bindings = _RustSearchBindings.open(
    configuration['libraryPath'] as String?,
  );
  final ownerId = configuration['ownerId']! as int;
  final failCatalogResultCallbackForTesting =
      configuration['failCatalogResultCallbackForTesting'] as bool? ?? false;
  final terminateWorkerAfterCatalogSyncForTesting =
      configuration['terminateWorkerAfterCatalogSyncForTesting'] as bool? ??
      false;
  int? index;
  int? catalog;
  commands.listen((message) {
    if (message is! List || message.length != 3) return;
    final id = message[0] as int;
    final operation = message[1] as String;
    final payload = message[2];
    try {
      Object? value;
      var indexMicros = 0;
      var searchMicros = 0;
      var ffiMicros = 0;
      switch (operation) {
        case 'initialize':
          index = bindings.createIndex(ownerId);
          value = true;
          break;
        case 'catalogInitialize':
          catalog ??= bindings.createCatalog(ownerId);
          value = true;
          break;
        case 'catalogInsert':
          value = bindings.insertCatalogTrack(catalog!, payload! as Uint8List);
          break;
        case 'catalogUpdate':
          final request = payload! as List<Object?>;
          bindings.updateCatalogTrack(
            catalog!,
            request[0]! as int,
            request[1]! as Uint8List,
          );
          value = true;
          break;
        case 'catalogRemove':
          bindings.removeCatalogTrack(catalog!, payload! as int);
          value = true;
          break;
        case 'catalogGet':
          value = bindings.getCatalogTrack(catalog!, payload! as int);
          break;
        case 'catalogResolve':
          final request = payload! as List<Object?>;
          value = bindings.resolveCatalogSource(
            catalog!,
            request[0]! as int,
            request[1]! as List<int>,
          );
          break;
        case 'catalogGetAll':
          value = bindings.getAllCatalogTracks(catalog!);
          break;
        case 'catalogCount':
          value = bindings.getCatalogTrackCount(catalog!);
          break;
        case 'catalogClear':
          bindings.clearCatalog(catalog!);
          value = true;
          break;
        case 'catalogSynchronize':
          final request = payload! as List<Object?>;
          value = bindings.synchronizeCatalog(
            catalog!,
            request[0]! as int,
            request[1]! as Uint8List,
            failResultCallback: failCatalogResultCallbackForTesting,
          );
          if (terminateWorkerAfterCatalogSyncForTesting) {
            Isolate.exit();
          }
          break;
        case 'update':
          final stopwatch = Stopwatch()..start();
          final songs = (payload! as List).cast<Song>();
          bindings.replaceIndex(index!, _encodeSongs(songs));
          stopwatch.stop();
          indexMicros = stopwatch.elapsedMicroseconds;
          ffiMicros = bindings.lastFfiCallDuration?.inMicroseconds ?? 0;
          value = true;
          break;
        case 'search':
          final stopwatch = Stopwatch()..start();
          value = bindings.search(index!, payload! as List<int>);
          stopwatch.stop();
          searchMicros = stopwatch.elapsedMicroseconds;
          ffiMicros = bindings.lastFfiCallDuration?.inMicroseconds ?? 0;
          break;
        case 'close':
          if (catalog != null) {
            final closingCatalog = catalog!;
            catalog = null;
            bindings.destroyCatalog(closingCatalog);
          }
          if (index != null) {
            final closingIndex = index!;
            index = null;
            bindings.destroyIndex(closingIndex);
          }
          replyTo.send(<Object?>[
            id,
            <String, Object?>{
              'ok': true,
              'value': true,
              'indexMicros': indexMicros,
              'searchMicros': searchMicros,
              'ffiMicros': ffiMicros,
            },
          ]);
          commands.close();
          return;
        default:
          throw ArgumentError.value(operation, 'operation');
      }
      replyTo.send(<Object?>[
        id,
        <String, Object?>{
          'ok': true,
          'value': value,
          'indexMicros': indexMicros,
          'searchMicros': searchMicros,
          'ffiMicros': ffiMicros,
        },
      ]);
    } catch (error, stackTrace) {
      if (operation == 'catalogSynchronize') {
        final revision =
            payload is List && payload.isNotEmpty && payload.first is int
            ? payload.first as int
            : 0;
        replyTo.send(<Object?>[
          id,
          <String, Object?>{
            'ok': true,
            'value': <String, Object?>{
              'kind': 'notApplied',
              'revision': revision,
              'statusCode': -1,
              'message': '$error\n$stackTrace',
            },
          },
        ]);
      } else {
        replyTo.send(<Object?>[
          id,
          <String, Object?>{'ok': false, 'error': '$error\n$stackTrace'},
        ]);
      }
      if (operation == 'close') commands.close();
    }
  });
  replyTo.send(commands.sendPort);
}

class _RustSearchBindings {
  _RustSearchBindings(this._library);

  final DynamicLibrary _library;
  Duration? lastFfiCallDuration;

  late final int Function() _createOwner = _library
      .lookupFunction<Uint64 Function(), int Function()>(
        'airpulse_search_owner_create',
      );
  late final int Function(int) _createForOwner = _library
      .lookupFunction<Uint64 Function(Uint64), int Function(int)>(
        'airpulse_search_index_create_for_owner',
      );
  late final int Function(int) _destroyOwner = _library
      .lookupFunction<Int32 Function(Uint64), int Function(int)>(
        'airpulse_search_owner_destroy',
      );
  late final int Function(int) _destroy = _library
      .lookupFunction<Int32 Function(Uint64), int Function(int)>(
        'airpulse_search_index_destroy',
      );
  late final int Function(
    int,
    int,
    Pointer<NativeFunction<_CopyIntoBufferNative>>,
  )
  _replace = _library
      .lookupFunction<
        Int32 Function(
          Uint64,
          IntPtr,
          Pointer<NativeFunction<_CopyIntoBufferNative>>,
        ),
        int Function(int, int, Pointer<NativeFunction<_CopyIntoBufferNative>>)
      >('airpulse_search_index_replace');
  late final int Function(
    int,
    int,
    Pointer<NativeFunction<_CopyIntoBufferNative>>,
    Pointer<NativeFunction<_ReturnHandleNative>>,
  )
  _search = _library
      .lookupFunction<
        Int32 Function(
          Uint64,
          IntPtr,
          Pointer<NativeFunction<_CopyIntoBufferNative>>,
          Pointer<NativeFunction<_ReturnHandleNative>>,
        ),
        int Function(
          int,
          int,
          Pointer<NativeFunction<_CopyIntoBufferNative>>,
          Pointer<NativeFunction<_ReturnHandleNative>>,
        )
      >('airpulse_search_index_search');
  late final int Function(int) _resultCount = _library
      .lookupFunction<IntPtr Function(Uint64), int Function(int)>(
        'airpulse_search_results_count',
      );
  late final int Function(
    int,
    int,
    Pointer<NativeFunction<_CopyOutBytesNative>>,
  )
  _resultIdCopy = _library
      .lookupFunction<
        Int32 Function(
          Uint64,
          IntPtr,
          Pointer<NativeFunction<_CopyOutBytesNative>>,
        ),
        int Function(int, int, Pointer<NativeFunction<_CopyOutBytesNative>>)
      >('airpulse_search_results_id_copy');
  late final int Function(int) _destroyResults = _library
      .lookupFunction<Int32 Function(Uint64), int Function(int)>(
        'airpulse_search_results_destroy',
      );
  late final int Function(int) _createCatalog = _library
      .lookupFunction<Uint64 Function(Uint64), int Function(int)>(
        'airpulse_catalog_v1_create_for_owner',
      );
  late final int Function(int) _destroyCatalog = _library
      .lookupFunction<Int32 Function(Uint64), int Function(int)>(
        'airpulse_catalog_v1_destroy',
      );
  late final int Function(
    int,
    int,
    Pointer<NativeFunction<_CopyIntoBufferNative>>,
    Pointer<NativeFunction<_CopyOutBytesNative>>,
  )
  _insertCatalogTrack = _library
      .lookupFunction<_CatalogInsertNative, _CatalogInsertDart>(
        'airpulse_catalog_v1_insert_track',
      );
  late final int Function(
    int,
    int,
    int,
    Pointer<NativeFunction<_CopyIntoBufferNative>>,
  )
  _updateCatalogTrack = _library
      .lookupFunction<_CatalogUpdateNative, _CatalogUpdateDart>(
        'airpulse_catalog_v1_update_track',
      );
  late final int Function(int, int) _removeCatalogTrack = _library
      .lookupFunction<Int32 Function(Uint64, Uint64), int Function(int, int)>(
        'airpulse_catalog_v1_remove_track',
      );
  late final int Function(
    int,
    int,
    Pointer<NativeFunction<_CopyOutBytesNative>>,
  )
  _getCatalogTrack = _library
      .lookupFunction<_CatalogTrackNative, _CatalogTrackDart>(
        'airpulse_catalog_v1_get_track',
      );
  late final int Function(int, Pointer<NativeFunction<_CopyOutBytesNative>>)
  _getAllCatalogTracks = _library
      .lookupFunction<_CatalogOutputNative, _CatalogOutputDart>(
        'airpulse_catalog_v1_get_all_tracks',
      );
  late final int Function(int, Pointer<NativeFunction<_CopyOutBytesNative>>)
  _getCatalogTrackCount = _library
      .lookupFunction<_CatalogOutputNative, _CatalogOutputDart>(
        'airpulse_catalog_v1_get_track_count',
      );
  late final int Function(int) _clearCatalog = _library
      .lookupFunction<Int32 Function(Uint64), int Function(int)>(
        'airpulse_catalog_v1_clear_catalog',
      );
  late final int Function(
    int,
    int,
    int,
    Pointer<NativeFunction<_CopyIntoBufferNative>>,
    Pointer<NativeFunction<_CopyOutBytesNative>>,
  )
  _resolveCatalogSource = _library
      .lookupFunction<_CatalogResolveNative, _CatalogResolveDart>(
        'airpulse_catalog_v1_resolve_source_id',
      );
  late final _CatalogSynchronizeDart _synchronizeCatalog = _library
      .lookupFunction<_CatalogSynchronizeNative, _CatalogSynchronizeDart>(
        'airpulse_catalog_v2_synchronize',
      );

  factory _RustSearchBindings.open(String? libraryPath) {
    final path = libraryPath ?? _defaultLibraryPath();
    return _RustSearchBindings(
      path == null
          ? DynamicLibrary.open('libairpulse_search.so')
          : DynamicLibrary.open(path),
    );
  }

  int createOwner() {
    final ownerId = _createOwner();
    if (ownerId == 0) {
      throw const LibrarySearchFfiException('Rust could not create an owner.');
    }
    return ownerId;
  }

  int createIndex(int ownerId) {
    final index = _createForOwner(ownerId);
    if (index == 0) {
      throw const LibrarySearchFfiException('Rust could not create the index.');
    }
    return index;
  }

  void destroyIndex(int index) {
    final status = _destroy(index);
    if (status != 0) _throwStatus('destroy index', status);
  }

  int createCatalog(int ownerId) {
    final catalog = _createCatalog(ownerId);
    if (catalog == 0) {
      throw const LibrarySearchFfiException(
        'Rust could not create the catalog.',
      );
    }
    return catalog;
  }

  void destroyCatalog(int catalog) {
    final status = _destroyCatalog(catalog);
    if (status != 0) _throwStatus('destroy catalog', status);
  }

  int insertCatalogTrack(int catalog, Uint8List data) {
    final output = _withInputAndOutput(
      'insert catalog track',
      data,
      (input, result) =>
          _insertCatalogTrack(catalog, data.length, input, result),
    );
    if (output!.length != 8) {
      throw const LibrarySearchFfiException(
        'Rust returned an invalid catalog track ID length.',
      );
    }
    return ByteData.sublistView(output).getUint64(0, Endian.little);
  }

  void updateCatalogTrack(int catalog, int trackId, Uint8List data) {
    _withInput(
      'update catalog track',
      data,
      (input) => _updateCatalogTrack(catalog, trackId, data.length, input),
    );
  }

  void removeCatalogTrack(int catalog, int trackId) {
    final status = _removeCatalogTrack(catalog, trackId);
    if (status != 0) _throwStatus('remove catalog track', status);
  }

  Uint8List getCatalogTrack(int catalog, int trackId) => _withOutput(
    'get catalog track',
    (output) => _getCatalogTrack(catalog, trackId, output),
  );

  int? resolveCatalogSource(int catalog, int sourceKind, List<int> sourceId) {
    final bytes = Uint8List.fromList(sourceId);
    final output = _withInputAndOutput(
      'resolve catalog source ID',
      bytes,
      (input, result) => _resolveCatalogSource(
        catalog,
        sourceKind,
        bytes.length,
        input,
        result,
      ),
      notFoundIsNull: true,
    );
    if (output == null) return null;
    if (output.length != 8) {
      throw const LibrarySearchFfiException(
        'Rust returned an invalid source identity length.',
      );
    }
    return ByteData.sublistView(output).getUint64(0, Endian.little);
  }

  Uint8List getAllCatalogTracks(int catalog) =>
      _withOutput('get all catalog tracks', (output) {
        return _getAllCatalogTracks(catalog, output);
      });

  int getCatalogTrackCount(int catalog) {
    final output = _withOutput(
      'get catalog track count',
      (callback) => _getCatalogTrackCount(catalog, callback),
    );
    if (output.length != 8) {
      throw const LibrarySearchFfiException(
        'Rust returned an invalid catalog count length.',
      );
    }
    return ByteData.sublistView(output).getUint64(0, Endian.little);
  }

  void clearCatalog(int catalog) {
    final status = _clearCatalog(catalog);
    if (status != 0) _throwStatus('clear catalog', status);
  }

  Map<String, Object?> synchronizeCatalog(
    int catalog,
    int revision,
    Uint8List data, {
    bool failResultCallback = false,
  }) {
    final input = _CatalogInputTransfer(data);
    final output = _CatalogOutputTransfer(failOnCopy: failResultCallback);
    try {
      final stopwatch = Stopwatch()..start();
      final status = _synchronizeCatalog(
        catalog,
        revision,
        data.length,
        input.callback.nativeFunction,
        output.callback.nativeFunction,
      );
      stopwatch.stop();
      lastFfiCallDuration = stopwatch.elapsed;
      if (input.error != null) {
        return <String, Object?>{
          'kind': 'notApplied',
          'revision': revision,
          'statusCode': _callbackFailed,
          'message': 'Could not copy catalog data into Rust: ${input.error}',
        };
      }
      if (status == _catalogSyncResultDeliveryFailed ||
          output.error != null ||
          (status == 0 && !output.wasCalled)) {
        return <String, Object?>{
          'kind': 'deliveryFailed',
          'revision': revision,
        };
      }
      if (status != 0) {
        return <String, Object?>{
          'kind': 'notApplied',
          'revision': revision,
          'statusCode': status,
          'message':
              'Rust catalog synchronization failed: '
              '${_statusDescription(status)}.',
        };
      }
      final bytes = output.takeBytes();
      if (bytes.length != 32) {
        return <String, Object?>{
          'kind': 'deliveryFailed',
          'revision': revision,
        };
      }
      final values = ByteData.sublistView(bytes);
      final deliveredRevision = values.getUint64(0, Endian.little);
      if (deliveredRevision != revision) {
        return <String, Object?>{
          'kind': 'deliveryFailed',
          'revision': revision,
        };
      }
      return <String, Object?>{
        'kind': 'applied',
        'revision': deliveredRevision,
        'inserted': values.getUint64(8, Endian.little),
        'updated': values.getUint64(16, Endian.little),
        'removed': values.getUint64(24, Endian.little),
      };
    } finally {
      input.close();
      output.close();
    }
  }

  void _withInput(
    String operation,
    Uint8List data,
    int Function(Pointer<NativeFunction<_CopyIntoBufferNative>>) call,
  ) {
    final input = _CatalogInputTransfer(data);
    try {
      final stopwatch = Stopwatch()..start();
      final status = call(input.callback.nativeFunction);
      stopwatch.stop();
      lastFfiCallDuration = stopwatch.elapsed;
      if (input.error != null) {
        throw LibrarySearchFfiException(
          'Could not copy catalog data into Rust: ${input.error}',
        );
      }
      if (status != 0) _throwStatus(operation, status);
    } finally {
      input.close();
    }
  }

  Uint8List _withOutput(
    String operation,
    int Function(Pointer<NativeFunction<_CopyOutBytesNative>>) call,
  ) {
    final output = _CatalogOutputTransfer();
    try {
      final stopwatch = Stopwatch()..start();
      final status = call(output.callback.nativeFunction);
      stopwatch.stop();
      lastFfiCallDuration = stopwatch.elapsed;
      if (output.error != null) {
        throw LibrarySearchFfiException(
          'Could not copy catalog data from Rust: ${output.error}',
        );
      }
      if (status != 0) _throwStatus(operation, status);
      return output.takeBytes();
    } finally {
      output.close();
    }
  }

  Uint8List? _withInputAndOutput(
    String operation,
    Uint8List data,
    int Function(
      Pointer<NativeFunction<_CopyIntoBufferNative>>,
      Pointer<NativeFunction<_CopyOutBytesNative>>,
    )
    call, {
    bool notFoundIsNull = false,
  }) {
    final input = _CatalogInputTransfer(data);
    final output = _CatalogOutputTransfer();
    try {
      final stopwatch = Stopwatch()..start();
      final status = call(
        input.callback.nativeFunction,
        output.callback.nativeFunction,
      );
      stopwatch.stop();
      lastFfiCallDuration = stopwatch.elapsed;
      if (input.error != null) {
        throw LibrarySearchFfiException(
          'Could not copy catalog data into Rust: ${input.error}',
        );
      }
      if (status == 7 && notFoundIsNull) return null;
      if (output.error != null) {
        throw LibrarySearchFfiException(
          'Could not copy catalog data from Rust: ${output.error}',
        );
      }
      if (status != 0) _throwStatus(operation, status);
      return output.takeBytes();
    } finally {
      input.close();
      output.close();
    }
  }

  void destroyOwner(int ownerId) {
    final status = _destroyOwner(ownerId);
    if (status != 0) _throwStatus('destroy owner resources', status);
  }

  void replaceIndex(int index, Uint8List data) {
    Object? callbackError;
    final copyData = NativeCallable<_CopyIntoBufferNative>.isolateLocal((
      Pointer<Uint8> destination,
      int length,
    ) {
      try {
        if (length != data.length || (length > 0 && destination == nullptr)) {
          throw const LibrarySearchFfiException(
            'Rust requested an invalid data buffer.',
          );
        }
        if (length > 0) {
          destination.asTypedList(length).setAll(0, data);
        }
        return 0;
      } catch (error) {
        callbackError = error;
        return 1;
      }
    }, exceptionalReturn: 1);
    try {
      final stopwatch = Stopwatch()..start();
      final status = _replace(index, data.length, copyData.nativeFunction);
      stopwatch.stop();
      lastFfiCallDuration = stopwatch.elapsed;
      if (callbackError != null) {
        throw LibrarySearchFfiException(
          'Could not copy index data into Rust: $callbackError',
        );
      }
      if (status != 0) _throwStatus('replace index', status);
    } finally {
      copyData.close();
    }
  }

  List<String> search(int index, List<int> query) {
    final queryBytes = Uint8List.fromList(query);
    Object? callbackError;
    var results = 0;
    final ids = <String>[];
    final copyQuery = NativeCallable<_CopyIntoBufferNative>.isolateLocal((
      Pointer<Uint8> destination,
      int length,
    ) {
      try {
        if (length != queryBytes.length ||
            (length > 0 && destination == nullptr)) {
          throw const LibrarySearchFfiException(
            'Rust requested an invalid query buffer.',
          );
        }
        if (length > 0) {
          destination.asTypedList(length).setAll(0, queryBytes);
        }
        return 0;
      } catch (error) {
        callbackError = error;
        return 1;
      }
    }, exceptionalReturn: 1);
    NativeCallable<_ReturnHandleNative>? returnResults;
    NativeCallable<_CopyOutBytesNative>? copyId;
    try {
      returnResults = NativeCallable<_ReturnHandleNative>.isolateLocal((
        int handle,
      ) {
        results = handle;
        return handle == 0 ? 1 : 0;
      }, exceptionalReturn: 1);
      copyId = NativeCallable<_CopyOutBytesNative>.isolateLocal((
        Pointer<Uint8> source,
        int length,
      ) {
        try {
          if (length < 0 || length > 16 * 1024 * 1024) {
            throw const LibrarySearchFfiException(
              'Rust returned an invalid ID length.',
            );
          }
          ids.add(
            length == 0
                ? ''
                : utf8.decode(
                    source.asTypedList(length),
                    allowMalformed: false,
                  ),
          );
          return 0;
        } catch (error) {
          callbackError = error;
          return 1;
        }
      }, exceptionalReturn: 1);

      final stopwatch = Stopwatch()..start();
      final status = _search(
        index,
        queryBytes.length,
        copyQuery.nativeFunction,
        returnResults.nativeFunction,
      );
      stopwatch.stop();
      lastFfiCallDuration = stopwatch.elapsed;
      if (callbackError != null) {
        throw LibrarySearchFfiException(
          'Could not transfer search data: $callbackError',
        );
      }
      if (status != 0) _throwStatus('search', status);
      if (results == 0) {
        throw const LibrarySearchFfiException(
          'Rust returned an invalid result handle.',
        );
      }
      final count = _resultCount(results);
      if (count < 0 || count > 1000000) {
        throw const LibrarySearchFfiException(
          'Rust returned an invalid result count.',
        );
      }
      for (var position = 0; position < count; position++) {
        final copyStatus = _resultIdCopy(
          results,
          position,
          copyId.nativeFunction,
        );
        if (callbackError != null) {
          throw LibrarySearchFfiException(
            'Could not decode a result ID: $callbackError',
          );
        }
        if (copyStatus != 0) _throwStatus('copy result ID', copyStatus);
      }
      return ids;
    } finally {
      try {
        if (results != 0) {
          final status = _destroyResults(results);
          if (status != 0) _throwStatus('destroy results', status);
        }
      } finally {
        copyId?.close();
        returnResults?.close();
        copyQuery.close();
      }
    }
  }

  Never _throwStatus(String operation, int status) {
    throw LibrarySearchFfiException(
      'Rust $operation failed: ${_statusDescription(status)}.',
    );
  }

  String _statusDescription(int status) => switch (status) {
    1 => 'invalid argument',
    2 => 'invalid UTF-8',
    3 => 'malformed input',
    4 => 'Rust panic was contained',
    5 => 'Dart callback failed',
    6 => 'duplicate source identity',
    7 => 'track not found',
    8 => 'source identity belongs to another track',
    9 => 'invalid source kind or identity',
    10 => 'source identity is ambiguous',
    11 => 'snapshot applied but result delivery failed',
    12 => 'snapshot revision is stale',
    _ => 'unknown status $status',
  };
}

class _CatalogInputTransfer {
  _CatalogInputTransfer(this.data);

  final Uint8List data;
  Object? error;

  late final NativeCallable<_CopyIntoBufferNative> callback =
      NativeCallable<_CopyIntoBufferNative>.isolateLocal((
        Pointer<Uint8> destination,
        int length,
      ) {
        try {
          if (length != data.length || (length > 0 && destination == nullptr)) {
            throw const LibrarySearchFfiException(
              'Rust requested an invalid catalog input buffer.',
            );
          }
          if (length > 0) {
            destination.asTypedList(length).setAll(0, data);
          }
          return 0;
        } catch (caught) {
          error = caught;
          return 1;
        }
      }, exceptionalReturn: 1);

  void close() => callback.close();
}

class _CatalogOutputTransfer {
  _CatalogOutputTransfer({this.failOnCopy = false});

  final bool failOnCopy;
  Object? error;
  Uint8List? _bytes;
  bool _called = false;
  bool get wasCalled => _called;

  late final NativeCallable<_CopyOutBytesNative> callback =
      NativeCallable<_CopyOutBytesNative>.isolateLocal((
        Pointer<Uint8> source,
        int length,
      ) {
        try {
          if (failOnCopy) {
            throw const LibrarySearchFfiException(
              'Injected catalog result callback failure.',
            );
          }
          if (_called || length < 0 || length > 256 * 1024 * 1024) {
            throw const LibrarySearchFfiException(
              'Rust returned an invalid catalog output length.',
            );
          }
          if (length > 0 && source == nullptr) {
            throw const LibrarySearchFfiException(
              'Rust returned a null catalog output buffer.',
            );
          }
          _bytes = length == 0
              ? Uint8List(0)
              : Uint8List.fromList(source.asTypedList(length));
          _called = true;
          return 0;
        } catch (caught) {
          error = caught;
          return 1;
        }
      }, exceptionalReturn: 1);

  Uint8List takeBytes() {
    if (!_called || _bytes == null) {
      throw const LibrarySearchFfiException(
        'Rust did not provide catalog output bytes.',
      );
    }
    return _bytes!;
  }

  void close() => callback.close();
}

String? _defaultLibraryPath() {
  if (Platform.isMacOS) {
    final executableDirectory = File(Platform.resolvedExecutable).parent;
    return '${executableDirectory.parent.path}/Frameworks/libairpulse_search.dylib';
  }
  return null;
}
