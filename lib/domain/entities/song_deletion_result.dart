enum SongDeletionStatus { completed, cancelled, rejected, partial, failed }

class SongDeletionResult {
  SongDeletionResult({
    required this.status,
    required Set<String> deletedSongIds,
    this.message,
  }) : deletedSongIds = Set.unmodifiable(deletedSongIds);

  final SongDeletionStatus status;
  final Set<String> deletedSongIds;
  final String? message;
}
