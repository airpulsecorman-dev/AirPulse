import 'dart:io';

import 'package:airpulse/domain/entities/song.dart';
import 'package:airpulse/services/library_search_ffi.dart';
import 'package:airpulse/services/library_search_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

const _rustLibraryPath = String.fromEnvironment('AIRPULSE_RUST_LIBRARY');
const _benchmarkEnabled = bool.fromEnvironment(
  'AIRPULSE_RUN_SEARCH_BENCHMARKS',
);

void main() {
  test(
    'compares Dart and Rust search at 1k, 5k, and 10k songs',
    () async {
      for (final size in [1000, 5000, 10000]) {
        await _benchmarkSize(size);
      }
    },
    skip: !_benchmarkEnabled
        ? 'Set AIRPULSE_RUN_SEARCH_BENCHMARKS=true to run timing measurements.'
        : _rustLibraryPath.isEmpty
        ? 'Set AIRPULSE_RUST_LIBRARY to a built native library.'
        : false,
  );
}

Future<void> _benchmarkSize(int size) async {
  final songs = List<Song>.generate(
    size,
    (index) => Song(
      id: 'song-$index',
      title: 'Track $index Café',
      artist: 'Artist ${index % 101} Álvaro',
      album: 'Album ${index % 251} 東京',
      filePath: '/synthetic/$index',
      duration: Duration(seconds: index),
    ),
    growable: false,
  );
  final updatedSongs = List<Song>.of(songs);
  final last = songs.last;
  updatedSongs[updatedSongs.length - 1] = Song(
    id: last.id,
    title: 'Updated marker Café',
    artist: last.artist,
    album: last.album,
    filePath: last.filePath,
    duration: last.duration,
  );
  const queries = ['track 15', 'artist 17', 'album 42', 'café', 'missing'];

  final dartEngine = DartLibrarySearchEngine();
  final dartStartup = Stopwatch()..start();
  await dartEngine.initialize();
  dartStartup.stop();
  final dartBeforeIndexRss = ProcessInfo.currentRss;
  final dartBuild = Stopwatch()..start();
  await dartEngine.updateIndex(songs);
  dartBuild.stop();
  final dartBuildRss = ProcessInfo.currentRss - dartBeforeIndexRss;
  final dartUpdate = Stopwatch()..start();
  await dartEngine.updateIndex(updatedSongs);
  dartUpdate.stop();

  final ffiEngine = FfiLibrarySearchEngine(libraryPath: _rustLibraryPath);
  final ffiStartup = Stopwatch()..start();
  await ffiEngine.initialize();
  ffiStartup.stop();
  final ffiBeforeIndexRss = ProcessInfo.currentRss;
  final ffiBuild = Stopwatch()..start();
  await ffiEngine.updateIndex(songs);
  ffiBuild.stop();
  final ffiBuildRss = ProcessInfo.currentRss - ffiBeforeIndexRss;
  final ffiBuildWorkerMicros =
      ffiEngine.lastIndexOperationDuration?.inMicroseconds;
  final ffiBuildCallMicros = ffiEngine.lastFfiCallDuration?.inMicroseconds;
  final ffiUpdate = Stopwatch()..start();
  await ffiEngine.updateIndex(updatedSongs);
  ffiUpdate.stop();
  final ffiUpdateWorkerMicros =
      ffiEngine.lastIndexOperationDuration?.inMicroseconds;
  final ffiUpdateCallMicros = ffiEngine.lastFfiCallDuration?.inMicroseconds;

  for (final query in queries) {
    final dartResults = await dartEngine.searchIds(query);
    final ffiResults = await ffiEngine.searchIds(query);
    expect(ffiResults, dartResults, reason: 'query "$query" at size $size');
  }
  expect(await dartEngine.searchIds('updated marker'), [last.id]);
  expect(await ffiEngine.searchIds('updated marker'), [last.id]);

  final dartSamples = <int>[];
  final ffiSamples = <int>[];
  final ffiWorkerSamples = <int>[];
  final ffiCallSamples = <int>[];
  final ffiMarshalSamples = <int>[];
  final ffiOverheadSamples = <int>[];
  for (var sample = 0; sample < 30; sample++) {
    for (final query in queries) {
      final dartWatch = Stopwatch()..start();
      await dartEngine.searchIds(query);
      dartWatch.stop();
      dartSamples.add(dartWatch.elapsedMicroseconds);

      final ffiWatch = Stopwatch()..start();
      await ffiEngine.searchIds(query);
      ffiWatch.stop();
      final totalMicros = ffiWatch.elapsedMicroseconds;
      final workerMicros =
          ffiEngine.lastSearchOperationDuration?.inMicroseconds ?? 0;
      final ffiCallMicros = ffiEngine.lastFfiCallDuration?.inMicroseconds ?? 0;
      ffiSamples.add(totalMicros);
      ffiWorkerSamples.add(workerMicros);
      ffiCallSamples.add(ffiCallMicros);
      ffiMarshalSamples.add(
        (workerMicros - ffiCallMicros).clamp(0, workerMicros),
      );
      ffiOverheadSamples.add(
        (totalMicros - workerMicros).clamp(0, totalMicros),
      );
    }
  }

  debugPrint(
    'SEARCH_BENCHMARK size=$size '
    'dartStartupUs=${dartStartup.elapsedMicroseconds} '
    'dartBuildUs=${dartBuild.elapsedMicroseconds} '
    'dartUpdateUs=${dartUpdate.elapsedMicroseconds} '
    'dartSearchMedianUs=${_median(dartSamples)} '
    'dartRssDeltaBytes=$dartBuildRss '
    'ffiStartupUs=${ffiStartup.elapsedMicroseconds} '
    'ffiBuildWallUs=${ffiBuild.elapsedMicroseconds} '
    'ffiBuildWorkerUs=$ffiBuildWorkerMicros '
    'ffiBuildCallUs=$ffiBuildCallMicros '
    'ffiUpdateWallUs=${ffiUpdate.elapsedMicroseconds} '
    'ffiUpdateWorkerUs=$ffiUpdateWorkerMicros '
    'ffiUpdateCallUs=$ffiUpdateCallMicros '
    'ffiSearchWallMedianUs=${_median(ffiSamples)} '
    'ffiSearchWorkerMedianUs=${_median(ffiWorkerSamples)} '
    'ffiSearchCallMedianUs=${_median(ffiCallSamples)} '
    'ffiMarshalMedianUs=${_median(ffiMarshalSamples)} '
    'isolateAndTransferMedianUs=${_median(ffiOverheadSamples)} '
    'ffiRssDeltaBytes=$ffiBuildRss',
  );

  await dartEngine.close();
  await ffiEngine.close();
}

int _median(List<int> samples) {
  final sorted = List<int>.of(samples)..sort();
  return sorted[sorted.length ~/ 2];
}
