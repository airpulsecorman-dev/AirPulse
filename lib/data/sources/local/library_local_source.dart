import 'dart:async';
import 'dart:io';
import 'dart:developer' show log;
import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import '../../../domain/entities/song.dart';
import '../../../domain/entities/song_deletion_result.dart';
import '../../models/song_model.dart' as app_models;
import '../../../core/debug/performance_metrics.dart';

class LibraryLocalSource {
  final OnAudioQuery _audioQuery = OnAudioQuery();

  static const _audioExtensions = {
    '.mpeg',
    ' .mp3',
    '.flac',
    '.aac',
    '.m4a',
    '.wav',
    '.ogg',
    '.opus',
    '.wma',
    '.aiff',
    '.aif',
  };

  Future<bool> requestPermissions() async {
    if (kIsWeb) return true;
    // macOS no requiere permission_handler
    if (Platform.isMacOS) return true;

    PermissionStatus status;
    if (Platform.isIOS) {
      status = await Permission.mediaLibrary.request();
    } else {
      // Android
      if (await Permission.audio.isGranted) {
        status = PermissionStatus.granted;
      } else {
        status = await Permission.audio.request();
        if (!status.isGranted) {
          // Fallback para Android < 13 donde el permiso es READ_EXTERNAL_STORAGE
          status = await Permission.storage.request();
        }
      }
      // Android 13+: solicitar permiso de notificaciones
      await Permission.notification.request();
      // Android 11+: solicitar acceso completo para poder borrar archivos
      if (await Permission.manageExternalStorage.isDenied) {
        await Permission.manageExternalStorage.request();
      }
    }
    return status.isGranted;
  }

  /// Escanea el sistema de archivos en macOS buscando canciones.
  Future<List<Song>> _fetchSongsMacOS() async {
    // En macOS sandbox, HOME apunta al contenedor de la app.
    // Usamos USER para construir el home real del usuario.
    final user = Platform.environment['USER'] ?? '';
    final home = user.isNotEmpty
        ? '/Users/$user'
        : (Platform.environment['HOME'] ?? '');
    final searchDirs = <Directory>[];
    // Carpetas comunes de música en macOS
    final candidates = [
      '$home/Music',
      '$home/Downloads',
      '$home/Desktop',
      '$home/Documents',
    ];

    for (final path in candidates) {
      final dir = Directory(path);
      final exists = await dir.exists();
      if (AirPulsePerformanceMetrics.isEnabled) {
        log('[AirPulse] Carpeta $path existe: $exists');
      }
      if (exists) searchDirs.add(dir);
    }

    // También buscar en carpetas de Documents/app si hay algo
    try {
      final appDocs = await getApplicationDocumentsDirectory();
      if (AirPulsePerformanceMetrics.isEnabled) {
        log('[AirPulse] App docs: ${appDocs.path}');
      }
      if (await appDocs.exists()) searchDirs.add(appDocs);
    } catch (e) {
      if (AirPulsePerformanceMetrics.isEnabled) {
        log('[AirPulse] Error obteniendo appDocs: $e');
      }
    }

    final songs = <Song>[];
    for (final dir in searchDirs) {
      final before = AirPulsePerformanceMetrics.isEnabled ? songs.length : null;
      await _scanDirectory(dir, songs);
      if (before != null) {
        log('[AirPulse] ${songs.length - before} canciones en ${dir.path}');
      }
    }
    if (AirPulsePerformanceMetrics.isEnabled) {
      log('[AirPulse] Total canciones encontradas: ${songs.length}');
    }
    return songs;
  }

  Future<void> _scanDirectory(Directory dir, List<Song> results) async {
    try {
      await for (final entity in dir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is File) {
          final ext = _extension(entity.path);
          if (_audioExtensions.contains(ext)) {
            results.add(await _mapFileToSong(entity));
          }
        }
      }
    } catch (_) {
      // Ignorar directorios sin acceso
    }
  }

  String _extension(String path) {
    final dot = path.lastIndexOf('.');
    if (dot == -1) return '';
    return path.substring(dot).toLowerCase();
  }

  Future<Song> _mapFileToSong(File file) async {
    final name = file.uri.pathSegments.last;
    final ext = _extension(name);
    String title = name.length > ext.length
        ? name.substring(0, name.length - ext.length)
        : name;
    String artist = 'Unknown';
    String album = 'Unknown';
    Duration duration = Duration.zero;
    String? artworkPath;
    final stat = file.statSync();

    try {
      final metadata = readMetadata(file, getImage: true);
      if (metadata.title != null && metadata.title!.isNotEmpty) {
        title = metadata.title!;
      }
      if (metadata.artist != null && metadata.artist!.isNotEmpty) {
        artist = metadata.artist!;
      }
      if (metadata.album != null && metadata.album!.isNotEmpty) {
        album = metadata.album!;
      }
      if (metadata.duration != null) {
        duration = metadata.duration!;
      }
      // Guardar artwork en caché si existe
      if (metadata.pictures.isNotEmpty) {
        final pic = metadata.pictures.first;
        final cacheDir = await getTemporaryDirectory();
        final artFile = File('${cacheDir.path}/${file.path.hashCode}.jpg');
        if (!await artFile.exists()) {
          await artFile.writeAsBytes(pic.bytes);
        }
        artworkPath = artFile.path;
      }
    } catch (e) {
      // Si no se pueden leer los metadatos, usar el nombre del archivo
    }

    return app_models.SongModel(
      id: file.path.hashCode.toString(),
      title: title,
      artist: artist,
      album: album,
      filePath: file.path,
      duration: duration,
      dateAdded: stat.modified,
      artworkPath: artworkPath,
    );
  }

  Future<List<Song>> fetchSongs() async {
    final stopwatch = AirPulsePerformanceMetrics.isEnabled
        ? AirPulsePerformanceMetrics.stopwatch()
        : null;
    if (kIsWeb) return [];
    // on_audio_query y permission_handler no tienen soporte macOS
    if (Platform.isMacOS) return _fetchSongsMacOS();

    final bool hasPermission;
    if (Platform.isIOS) {
      hasPermission = await Permission.mediaLibrary.isGranted;
    } else {
      hasPermission =
          await Permission.audio.isGranted ||
          await Permission.storage.isGranted;
    }
    if (!hasPermission) {
      if (AirPulsePerformanceMetrics.isEnabled) {
        AirPulsePerformanceMetrics.log(
          'mediastore_fetch',
          stopwatch: stopwatch,
          songs: 0,
          status: 'permission_denied',
        );
      }
      return [];
    }
    final queryStopwatch = AirPulsePerformanceMetrics.isEnabled
        ? AirPulsePerformanceMetrics.stopwatch()
        : null;
    final songs = await _audioQuery.querySongs(
      sortType: SongSortType.TITLE,
      orderType: OrderType.ASC_OR_SMALLER,
      uriType: UriType.EXTERNAL,
    );
    if (AirPulsePerformanceMetrics.isEnabled) {
      AirPulsePerformanceMetrics.log(
        'mediastore_query',
        stopwatch: queryStopwatch,
        count: songs.length,
      );
    }
    final filterStopwatch = AirPulsePerformanceMetrics.isEnabled
        ? AirPulsePerformanceMetrics.stopwatch()
        : null;
    final filtered = songs.where(_isRealMusic).toList();
    if (AirPulsePerformanceMetrics.isEnabled) {
      AirPulsePerformanceMetrics.log(
        'library_song_filter',
        stopwatch: filterStopwatch,
        count: filtered.length,
      );
    }
    final modelStopwatch = AirPulsePerformanceMetrics.isEnabled
        ? AirPulsePerformanceMetrics.stopwatch()
        : null;
    final result = await Future.wait(filtered.map(_mapToSong));
    if (AirPulsePerformanceMetrics.isEnabled) {
      AirPulsePerformanceMetrics.log(
        'library_song_models',
        stopwatch: modelStopwatch,
        songs: result.length,
        concurrency: AirPulsePerformanceMetrics.maxArtworkConcurrency,
      );
      AirPulsePerformanceMetrics.log(
        'mediastore_fetch',
        stopwatch: stopwatch,
        songs: result.length,
      );
    }
    return result;
  }

  bool _isRealMusic(SongModel song) {
    final path = song.data.toLowerCase();
    // Excluir audios de WhatsApp que no sean MP3 reales
    final isWhatsAppAudio = path.contains('whatsapp') && !path.endsWith('.mp3');
    return !isWhatsAppAudio;
  }

  static const _libraryChannel = MethodChannel('com.airpulse/library');

  Future<SongDeletionResult> deleteSongs(List<Song> songs) async {
    if (songs.isEmpty) {
      return SongDeletionResult(
        status: SongDeletionStatus.completed,
        deletedSongIds: const {},
      );
    }
    if (kIsWeb) {
      return SongDeletionResult(
        status: SongDeletionStatus.failed,
        deletedSongIds: const {},
        message: 'Song deletion is not supported on web.',
      );
    }
    if (Platform.isAndroid) {
      final filePaths = songs.map((s) => s.filePath).toList();
      final songIds = songs.map((s) => s.id).toList();
      final response = await _libraryChannel.invokeMapMethod<String, Object?>(
        'deleteSongs',
        {'filePaths': filePaths, 'songIds': songIds},
      );
      if (response == null ||
          response['status'] is! String ||
          response['deletedSongIds'] is! List) {
        throw const FormatException(
          'The native song deletion response is malformed.',
        );
      }

      final statusName = response['status']! as String;
      final status = switch (statusName) {
        'completed' => SongDeletionStatus.completed,
        'cancelled' => SongDeletionStatus.cancelled,
        'rejected' => SongDeletionStatus.rejected,
        'partial' => SongDeletionStatus.partial,
        'failed' => SongDeletionStatus.failed,
        _ => null,
      };
      if (status == null) {
        throw FormatException(
          'Unknown native song deletion status: $statusName',
        );
      }
      final rawDeletedIds = response['deletedSongIds']! as List;
      if (rawDeletedIds.any((id) => id is! String)) {
        throw const FormatException(
          'The native song deletion response contains an invalid song ID.',
        );
      }
      final deletedSongIds = rawDeletedIds.cast<String>().toSet();
      final requestedIds = songIds.toSet();
      if (!requestedIds.containsAll(deletedSongIds) ||
          (status == SongDeletionStatus.completed &&
              !deletedSongIds.containsAll(requestedIds))) {
        throw const FormatException(
          'The native song deletion response does not match the request.',
        );
      }
      return SongDeletionResult(
        status: status,
        deletedSongIds: deletedSongIds,
        message: response['message'] as String?,
      );
    }

    final deletedSongIds = <String>{};
    final failures = <String>[];
    for (final song in songs) {
      try {
        final file = File(song.filePath);
        if (!await file.exists()) {
          failures.add('The song file could not be verified before deletion.');
          continue;
        }
        await file.delete();
        if (!await file.exists()) {
          deletedSongIds.add(song.id);
        } else {
          failures.add('A song file still exists after deletion.');
        }
      } catch (error) {
        failures.add(error.toString());
        log('[AirPulse] Error al borrar una canción: $error');
      }
    }

    final status = deletedSongIds.isEmpty
        ? SongDeletionStatus.failed
        : failures.isEmpty
        ? SongDeletionStatus.completed
        : SongDeletionStatus.partial;
    return SongDeletionResult(
      status: status,
      deletedSongIds: deletedSongIds,
      message: failures.isEmpty ? null : failures.join('\n'),
    );
  }

  Future<List<Song>> searchSongs(String query) async {
    final all = await fetchSongs();
    final q = query.toLowerCase();
    return all
        .where(
          (s) =>
              s.title.toLowerCase().contains(q) ||
              s.artist.toLowerCase().contains(q) ||
              s.album.toLowerCase().contains(q),
        )
        .toList();
  }

  Future<Song> _mapToSong(SongModel audioSong) async {
    String? artworkPath;
    final artworkStopwatch = AirPulsePerformanceMetrics.isEnabled
        ? AirPulsePerformanceMetrics.stopwatch()
        : null;
    if (AirPulsePerformanceMetrics.isEnabled) {
      AirPulsePerformanceMetrics.beginArtworkQuery();
    }
    var artworkCreated = 0;
    var artworkReused = 0;
    var artworkErrors = 0;
    try {
      final Uint8List? bytes = await _audioQuery.queryArtwork(
        audioSong.id,
        ArtworkType.AUDIO,
        quality: 100,
      );
      if (bytes != null && bytes.isNotEmpty) {
        final cacheDir = await getTemporaryDirectory();
        final artFile = File('${cacheDir.path}/artwork_${audioSong.id}.jpg');
        if (!await artFile.exists()) {
          await artFile.writeAsBytes(bytes);
          if (AirPulsePerformanceMetrics.isEnabled) artworkCreated = 1;
        } else {
          if (AirPulsePerformanceMetrics.isEnabled) artworkReused = 1;
        }
        artworkPath = artFile.path;
      }
    } catch (_) {
      if (AirPulsePerformanceMetrics.isEnabled) artworkErrors = 1;
      // Sin artwork disponible
    } finally {
      if (AirPulsePerformanceMetrics.isEnabled) {
        AirPulsePerformanceMetrics.endArtworkQuery();
      }
    }
    if (AirPulsePerformanceMetrics.isEnabled) {
      AirPulsePerformanceMetrics.log(
        'library_artwork_query',
        stopwatch: artworkStopwatch,
        count: artworkPath == null ? 0 : 1,
        created: artworkCreated,
        reused: artworkReused,
        errors: artworkErrors,
        concurrency: AirPulsePerformanceMetrics.maxArtworkConcurrency,
      );
    }
    return app_models.SongModel(
      id: audioSong.id.toString(),
      title: audioSong.title,
      artist: audioSong.artist ?? 'Unknown',
      album: audioSong.album ?? 'Unknown',
      filePath: audioSong.data,
      duration: Duration(milliseconds: audioSong.duration ?? 0),
      trackNumber: audioSong.track ?? 0,
      artworkPath: artworkPath,
    );
  }
}
