class RemoteQueueEntry {
  final String itemId;
  final String playlistItemId;

  const RemoteQueueEntry({
    required this.itemId,
    required this.playlistItemId,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RemoteQueueEntry &&
          runtimeType == other.runtimeType &&
          itemId == other.itemId &&
          playlistItemId == other.playlistItemId;

  @override
  int get hashCode => Object.hash(itemId, playlistItemId);
}

class RemoteQueueProtocol {
  RemoteQueueProtocol._();

  /// Jellyfin and Emby validate `GeneralCommand.Name` against `GeneralCommandType`.
  /// `PlayNext` is a standard member, so Moonfin queue edits ride in its
  /// `Arguments` map under [actionKey].
  static const String commandName = 'PlayNext';
  static const String actionKey = 'MoonfinQueueAction';
  static const String playlistItemIdKey = 'PlaylistItemId';
  static const String indexKey = 'Index';
  static const String targetIndexKey = 'TargetIndex';

  static const String actionJump = 'jump';
  static const String actionRemove = 'remove';
  static const String actionReorder = 'reorder';

  static String normalizeId(String id) => id.replaceAll('-', '').toLowerCase();

  static bool supportsMoonfinQueueControl(Map<String, dynamic> session) {
    final client = session['Client']?.toString().toLowerCase() ?? '';
    if (!client.contains('moonfin')) return false;
    final capabilities = session['Capabilities'];
    final commands =
        session['SupportedCommands'] ??
        (capabilities is Map ? capabilities['SupportedCommands'] : null);
    if (commands is! List) return false;
    return commands.whereType<String>().any(
      (cmd) => cmd.toLowerCase() == 'playnext',
    );
  }

  static Map<String, String> jumpArgs({
    required String playlistItemId,
    required int index,
  }) => {
    actionKey: actionJump,
    playlistItemIdKey: playlistItemId,
    indexKey: '$index',
  };

  static Map<String, String> removeArgs({
    required String playlistItemId,
    required int index,
  }) => {
    actionKey: actionRemove,
    playlistItemIdKey: playlistItemId,
    indexKey: '$index',
  };

  static Map<String, String> reorderArgs({
    required String playlistItemId,
    required int index,
    required int targetIndex,
  }) => {
    actionKey: actionReorder,
    playlistItemIdKey: playlistItemId,
    indexKey: '$index',
    targetIndexKey: '$targetIndex',
  };

  static List<RemoteQueueEntry> parseNowPlayingQueue(
    Map<String, dynamic> session,
  ) {
    final seenIds = <String, int>{};
    String uniqueId(String raw) {
      final count = seenIds[raw] ?? 0;
      seenIds[raw] = count + 1;
      return count == 0 ? raw : '$raw#$count';
    }

    final rawQueue = session['NowPlayingQueue'];
    if (rawQueue is List && rawQueue.isNotEmpty) {
      final entries = <RemoteQueueEntry>[];
      for (var i = 0; i < rawQueue.length; i++) {
        final rawEntry = rawQueue[i];
        if (rawEntry is! Map) continue;
        final id = rawEntry['Id']?.toString() ?? '';
        if (id.isEmpty) continue;
        final rawEntryId = rawEntry['PlaylistItemId']?.toString() ?? '';
        final entryId = uniqueId(
          rawEntryId.isNotEmpty ? rawEntryId : 'queue-$i-$id',
        );
        entries.add(RemoteQueueEntry(itemId: id, playlistItemId: entryId));
      }
      if (entries.isNotEmpty) return entries;
    }

    final fullItems = session['NowPlayingQueueFullItems'];
    if (fullItems is List && fullItems.isNotEmpty) {
      final entries = <RemoteQueueEntry>[];
      for (var i = 0; i < fullItems.length; i++) {
        final rawItem = fullItems[i];
        if (rawItem is! Map) continue;
        final id = rawItem['Id']?.toString() ?? '';
        if (id.isEmpty) continue;
        final rawEntryId = rawItem['PlaylistItemId']?.toString() ?? '';
        final entryId = uniqueId(
          rawEntryId.isNotEmpty ? rawEntryId : 'queue-$i-$id',
        );
        entries.add(RemoteQueueEntry(itemId: id, playlistItemId: entryId));
      }
      if (entries.isNotEmpty) return entries;
    }

    final nowPlaying = session['NowPlayingItem'];
    if (nowPlaying is Map) {
      final id = nowPlaying['Id']?.toString() ?? '';
      if (id.isNotEmpty) {
        final playState = session['PlayState'];
        final rawEntryId =
            session['PlaylistItemId']?.toString() ??
            (playState is Map ? playState['PlaylistItemId']?.toString() : null) ??
            '';
        return [
          RemoteQueueEntry(
            itemId: id,
            playlistItemId: rawEntryId.isNotEmpty ? rawEntryId : 'current',
          ),
        ];
      }
    }

    return const [];
  }

  static int resolveCurrentQueueIndex(
    Map<String, dynamic> session,
    List<RemoteQueueEntry> queue,
  ) {
    if (queue.isEmpty) return -1;

    final playState = session['PlayState'];
    final playlistItemId =
        session['PlaylistItemId']?.toString() ??
        (playState is Map ? playState['PlaylistItemId']?.toString() : null);
    if (playlistItemId != null && playlistItemId.isNotEmpty) {
      final idx = queue.indexWhere((e) => e.playlistItemId == playlistItemId);
      if (idx >= 0) return idx;
    }

    final nowPlaying = session['NowPlayingItem'];
    final nowPlayingId = nowPlaying is Map ? nowPlaying['Id']?.toString() : null;
    if (nowPlayingId != null && nowPlayingId.isNotEmpty) {
      final normalized = normalizeId(nowPlayingId);
      final idx = queue.indexWhere((e) => normalizeId(e.itemId) == normalized);
      if (idx >= 0) return idx;
    }

    return nowPlaying is Map ? 0 : -1;
  }
}
