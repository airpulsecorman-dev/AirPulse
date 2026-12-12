import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../domain/entities/song.dart';
import 'library_search_service.dart';

LibrarySearchEngine createNativeLibrarySearchEngine({String? libraryPath}) =>
    FfiLibrarySearchEngine(libraryPath: libraryPath);

class FfiLibrarySearchEngine extends LibrarySearchEngine {
  FfiLibrarySearchEngine({this.libraryPath});

  final String? libraryPath;
  final ReceivePort _responses = ReceivePort();
  final Map<int, Completer<Object?>> _pending = {};
  Isolate? _isolate;
  SendPort? _commands;
  StreamSubscription<dynamic>? _responseSubscription;
  Completer<SendPort>? _readyCompleter;
  Future<void>? _initialization;
  Future<void>? _closeFuture;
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
      _isolate = await Isolate.spawn(
        _librarySearchWorker,
        <String, Object?>{
          'replyTo': _responses.sendPort,
          'libraryPath': libraryPath,
        },
        onError: _responses.sendPort,
        onExit: _responses.sendPort,
        errorsAreFatal: true,
      );
      if (_closed) {
        _isolate?.kill(priority: Isolate.immediate);
        _isolate = null;
        throw const LibrarySearchFfiException('The FFI engine was closed.');
      }
      _commands = await readyFuture;
      await _request('initialize');
    } catch (_) {
      _closed = true;
      _isolate?.kill(priority: Isolate.immediate);
      _isolate = null;
      _commands = null;
      await _responseSubscription?.cancel();
      _responseSubscription = null;
      _responses.close();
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
      _isolate?.kill(priority: Isolate.immediate);
      _isolate = null;
      _commands = null;
      await _responseSubscription?.cancel();
      _responseSubscription = null;
      _responses.close();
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
      _commands = null;
      _isolate = null;
      if (_pending.isNotEmpty) {
        _failPending(
          const LibrarySearchFfiException(
            'The FFI isolate exited unexpectedly.',
          ),
        );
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
  Pointer<Void>? index;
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
          index = bindings.createIndex();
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

  late final Pointer<Void> Function() _create = _library
      .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
        'airpulse_search_index_create',
      );
  late final int Function(Pointer<Void>) _destroy = _library
      .lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('airpulse_search_index_destroy');
  late final int Function(Pointer<Void>, Pointer<Uint8>, int) _replace =
      _library.lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Uint8>, IntPtr),
        int Function(Pointer<Void>, Pointer<Uint8>, int)
      >('airpulse_search_index_replace');
  late final int Function(
    Pointer<Void>,
    Pointer<Uint8>,
    int,
    Pointer<Pointer<Void>>,
  )
  _search = _library
      .lookupFunction<
        Int32 Function(
          Pointer<Void>,
          Pointer<Uint8>,
          IntPtr,
          Pointer<Pointer<Void>>,
        ),
        int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Pointer<Void>>)
      >('airpulse_search_index_search');
  late final int Function(Pointer<Void>) _resultCount = _library
      .lookupFunction<
        IntPtr Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('airpulse_search_results_count');
  late final Pointer<Uint8> Function(Pointer<Void>, int, Pointer<IntPtr>)
  _resultIdAt = _library
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>, IntPtr, Pointer<IntPtr>),
        Pointer<Uint8> Function(Pointer<Void>, int, Pointer<IntPtr>)
      >('airpulse_search_results_id_at');
  late final int Function(Pointer<Void>) _destroyResults = _library
      .lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('airpulse_search_results_destroy');
  late final Pointer<Void> Function(int) _malloc = DynamicLibrary.process()
      .lookupFunction<
        Pointer<Void> Function(IntPtr),
        Pointer<Void> Function(int)
      >('malloc');
  late final void Function(Pointer<Void>) _free = DynamicLibrary.process()
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('free');

  factory _RustSearchBindings.open(String? libraryPath) {
    final path = libraryPath ?? _defaultLibraryPath();
    return _RustSearchBindings(
      path == null
          ? DynamicLibrary.open('libairpulse_search.so')
          : DynamicLibrary.open(path),
    );
  }

  Pointer<Void> createIndex() {
    final index = _create();
    if (index == nullptr) {
      throw const LibrarySearchFfiException('Rust could not create the index.');
    }
    return index;
  }

  void destroyIndex(Pointer<Void> index) {
    final status = _destroy(index);
    if (status != 0) _throwStatus('destroy index', status);
  }

  void replaceIndex(Pointer<Void> index, Uint8List data) {
    final pointer = _allocate(data);
    try {
      final stopwatch = Stopwatch()..start();
      final status = _replace(index, pointer.cast<Uint8>(), data.length);
      stopwatch.stop();
      lastFfiCallDuration = stopwatch.elapsed;
      if (status != 0) _throwStatus('replace index', status);
    } finally {
      _free(pointer);
    }
  }

  List<String> search(Pointer<Void> index, List<int> query) {
    final queryBytes = Uint8List.fromList(query);
    final queryPointer = _allocate(queryBytes);
    try {
      final resultPointerPointer = _allocatePointer();
      Pointer<Void> results = nullptr;
      try {
        final stopwatch = Stopwatch()..start();
        final status = _search(
          index,
          queryPointer.cast<Uint8>(),
          queryBytes.length,
          resultPointerPointer,
        );
        stopwatch.stop();
        lastFfiCallDuration = stopwatch.elapsed;
        if (status != 0) _throwStatus('search', status);
        results = resultPointerPointer.value;
        if (results == nullptr) {
          throw const LibrarySearchFfiException(
            'Rust returned a null result handle.',
          );
        }
        final count = _resultCount(results);
        if (count < 0 || count > 1000000) {
          throw const LibrarySearchFfiException(
            'Rust returned an invalid count.',
          );
        }
        final ids = <String>[];
        for (var position = 0; position < count; position++) {
          final idLength = _allocateSize();
          try {
            final idPointer = _resultIdAt(
              results,
              position,
              idLength.cast<IntPtr>(),
            );
            final length = idLength.cast<IntPtr>().value;
            if (idPointer == nullptr ||
                length < 0 ||
                length > 16 * 1024 * 1024) {
              throw const LibrarySearchFfiException(
                'Rust returned an invalid ID.',
              );
            }
            ids.add(
              utf8.decode(idPointer.asTypedList(length), allowMalformed: false),
            );
          } finally {
            _free(idLength);
          }
        }
        return ids;
      } finally {
        try {
          if (results != nullptr) {
            final status = _destroyResults(results);
            if (status != 0) _throwStatus('destroy results', status);
          }
        } finally {
          calloc.free(resultPointerPointer);
        }
      }
    } finally {
      _free(queryPointer);
    }
  }

  Pointer<Void> _allocate(Uint8List bytes) {
    final pointer = _malloc(bytes.isEmpty ? 1 : bytes.length);
    if (pointer == nullptr) {
      throw const LibrarySearchFfiException('Native memory allocation failed.');
    }
    if (bytes.isNotEmpty) {
      pointer.cast<Uint8>().asTypedList(bytes.length).setAll(0, bytes);
    }
    return pointer;
  }

  Pointer<Pointer<Void>> _allocatePointer() => calloc<Pointer<Void>>();

  Pointer<Void> _allocateSize() {
    final pointer = _malloc(sizeOf<IntPtr>());
    if (pointer == nullptr) {
      throw const LibrarySearchFfiException('Native memory allocation failed.');
    }
    return pointer;
  }

  Never _throwStatus(String operation, int status) {
    final description = switch (status) {
      1 => 'invalid argument',
      2 => 'invalid UTF-8',
      3 => 'malformed input',
      4 => 'Rust panic was contained',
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
