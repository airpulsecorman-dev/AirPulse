import 'dart:developer' as developer;

import 'package:flutter/foundation.dart';

class AirPulsePerformanceMetrics {
  static const bool isEnabled = kDebugMode || kProfileMode;

  static int _activeArtworkQueries = 0;
  static int _maxArtworkConcurrency = 0;

  static String get platform {
    if (kIsWeb) return 'web';
    return defaultTargetPlatform.name;
  }

  static Stopwatch? stopwatch() {
    if (!isEnabled) return null;
    return Stopwatch()..start();
  }

  static void beginArtworkQuery() {
    if (!isEnabled) return;
    _activeArtworkQueries++;
    if (_activeArtworkQueries > _maxArtworkConcurrency) {
      _maxArtworkConcurrency = _activeArtworkQueries;
    }
  }

  static void endArtworkQuery() {
    if (!isEnabled) return;
    if (_activeArtworkQueries > 0) _activeArtworkQueries--;
  }

  static int get maxArtworkConcurrency => _maxArtworkConcurrency;

  static void log(
    String operation, {
    Stopwatch? stopwatch,
    int? count,
    int? songs,
    int? albums,
    int? artists,
    int? results,
    int? examined,
    int? errors,
    int? created,
    int? reused,
    int? concurrency,
    String status = 'success',
  }) {
    if (!isEnabled) return;
    final fields = <String>[
      '[AIRPULSE_PERF]',
      'operation=$operation',
      'platform=$platform',
      if (stopwatch != null) 'duration_ms=${stopwatch.elapsedMilliseconds}',
      if (count != null) 'count=$count',
      if (songs != null) 'songs_count=$songs',
      if (albums != null) 'albums_count=$albums',
      if (artists != null) 'artists_count=$artists',
      if (results != null) 'results_count=$results',
      if (examined != null) 'examined_count=$examined',
      if (errors != null) 'errors_count=$errors',
      if (created != null) 'created_count=$created',
      if (reused != null) 'reused_count=$reused',
      if (concurrency != null) 'concurrency=$concurrency',
      'status=$status',
    ];
    developer.log(fields.join(' '), name: 'AirPulse.Performance');
  }
}
