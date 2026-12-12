import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../domain/entities/song.dart';
import 'library_search_service.dart';

LibrarySearchEngine createNativeLibrarySearchEngine({String? libraryPath}) =>
    FfiLibrarySearchEngine(libraryPath: libraryPath);

typedef _CopyIntoBufferNative = Int32 Function(Pointer<Uint8>, IntPtr);
typedef _CopyOutBytesNative = Int32 Function(Pointer<Uint8>, IntPtr);
typedef _ReturnHandleNative = Int32 Function(Uint64);

class FfiLibrarySearchEngine extends LibrarySearchEngine {
  FfiLibrarySearchEngine({this.libraryPath});

  final String? libraryPath;
  final ReceivePort _responses = ReceivePort();
  final Map<int, Completer<Object?>> _pending = {};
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
    } catch (_) {
      _closed = true;
      final isolate = _isolate;
      if (isolate != null) {
        isolate.kill(priority: Isolate.immediate);
        await _isolateExitCompleter!.future;
      } else if (_ownerId != null) {
        _destroyNativeOwnerResources();
      }
      _isolate = null;
      _commands = null;
      _closeResponses();
      rethrow;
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
    try {
      if (commands != null) {
        await _request('close');
      } else if (initialization != null) {
        await initialization.then<void>(
          (_) {},
          onError: (Object _, StackTrace __) {},
        );
      }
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
      if (_pending.isNotEmpty) {
        _failPending(
          const LibrarySearchFfiException(
            'The FFI isolate exited unexpectedly.',
          ),
        );
      }
      try {
        _destroyNativeOwnerResources();
      } finally {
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
      _failPending(error);
      return;
    }
    if (message is! List || message.length != 2) return;
    final id = message[0] as int;
    final completer = _pending.remove(id);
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

  void _failPending(Object error) {
    for (final completer in _pending.values) {
      if (!completer.isCompleted) completer.completeError(error);
    }
    _pending.clear();
  }

  void _destroyNativeOwnerResources() {
    final ownerId = _ownerId;
    if (ownerId == null) return;
    final bindings = _cleanupBindings ?? _RustSearchBindings.open(libraryPath);
    bindings.destroyOwner(ownerId);
    _ownerId = null;
    _cleanupBindings = null;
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

void _librarySearchWorker(Map<String, Object?> configuration) {
  final replyTo = configuration['replyTo']! as SendPort;
  final commands = ReceivePort();
  final bindings = _RustSearchBindings.open(
    configuration['libraryPath'] as String?,
  );
  final ownerId = configuration['ownerId']! as int;
  int? index;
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
      replyTo.send(<Object?>[
        id,
        <String, Object?>{'ok': false, 'error': '$error\n$stackTrace'},
      ]);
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
    final description = switch (status) {
      1 => 'invalid argument',
      2 => 'invalid UTF-8',
      3 => 'malformed input',
      4 => 'Rust panic was contained',
      5 => 'Dart callback failed',
      _ => 'unknown status $status',
    };
    throw LibrarySearchFfiException('Rust $operation failed: $description.');
  }
}

String? _defaultLibraryPath() {
  if (Platform.isMacOS) {
    final executableDirectory = File(Platform.resolvedExecutable).parent;
    return '${executableDirectory.parent.path}/Frameworks/libairpulse_search.dylib';
  }
  return null;
}
