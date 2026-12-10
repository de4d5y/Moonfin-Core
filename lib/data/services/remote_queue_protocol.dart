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

class RemoteQueueSnapshot {
  final String sourceDeviceId;
  final int revision;
  final String? currentPlaylistItemId;
  final int currentIndex;
  final List<RemoteQueueEntry> entries;
  final DateTime receivedAt;

  const RemoteQueueSnapshot({
    required this.sourceDeviceId,
    required this.revision,
    required this.currentPlaylistItemId,
    required this.currentIndex,
    required this.entries,
    required this.receivedAt,
  });
}

class RemoteQueueSnapshotChunk {
  final String sourceDeviceId;
  final int revision;
  final String? currentPlaylistItemId;
  final int currentIndex;
  final int totalCount;
  final int chunkIndex;
  final int chunkCount;
  final List<RemoteQueueEntry> entries;

  const RemoteQueueSnapshotChunk({
    required this.sourceDeviceId,
    required this.revision,
    required this.currentPlaylistItemId,
    required this.currentIndex,
    required this.totalCount,
    required this.chunkIndex,
    required this.chunkCount,
    required this.entries,
  });
}

class _PendingSnapshot {
  final int revision;
  final int chunkCount;
  String? currentPlaylistItemId;
  int currentIndex;
  final Map<int, List<RemoteQueueEntry>> chunks = {};

  _PendingSnapshot({
    required this.revision,
    required this.chunkCount,
    required this.currentPlaylistItemId,
    required this.currentIndex,
  });
}

class RemoteQueueSnapshotAssembler {
  final Map<String, int> _lastCompletedRevision = {};
  final Map<String, _PendingSnapshot> _pending = {};

  RemoteQueueSnapshot? addChunk(RemoteQueueSnapshotChunk chunk) {
    if (chunk.chunkCount <= 0 ||
        chunk.chunkIndex < 0 ||
        chunk.chunkIndex >= chunk.chunkCount) {
      return null;
    }

    final lastCompleted = _lastCompletedRevision[chunk.sourceDeviceId];
    if (lastCompleted != null && chunk.revision <= lastCompleted) {
      return null;
    }

    var pending = _pending[chunk.sourceDeviceId];
    if (pending != null) {
      if (chunk.revision < pending.revision) {
        return null;
      }
      if (chunk.revision > pending.revision ||
          chunk.chunkCount != pending.chunkCount) {
        pending = _PendingSnapshot(
          revision: chunk.revision,
          chunkCount: chunk.chunkCount,
          currentPlaylistItemId: chunk.currentPlaylistItemId,
          currentIndex: chunk.currentIndex,
        );
        _pending[chunk.sourceDeviceId] = pending;
      } else {
        if (chunk.currentPlaylistItemId != null &&
            chunk.currentPlaylistItemId!.isNotEmpty) {
          pending.currentPlaylistItemId = chunk.currentPlaylistItemId;
        }
        if (chunk.currentIndex >= 0) {
          pending.currentIndex = chunk.currentIndex;
        }
      }
    } else {
      pending = _PendingSnapshot(
        revision: chunk.revision,
        chunkCount: chunk.chunkCount,
        currentPlaylistItemId: chunk.currentPlaylistItemId,
        currentIndex: chunk.currentIndex,
      );
      _pending[chunk.sourceDeviceId] = pending;
    }

    pending.chunks[chunk.chunkIndex] = chunk.entries;
    if (pending.chunks.length < pending.chunkCount) {
      return null;
    }

    final entries = <RemoteQueueEntry>[];
    for (var i = 0; i < pending.chunkCount; i++) {
      final chunkEntries = pending.chunks[i];
      if (chunkEntries == null) return null;
      entries.addAll(chunkEntries);
    }

    _lastCompletedRevision[chunk.sourceDeviceId] = pending.revision;
    _pending.remove(chunk.sourceDeviceId);

    return RemoteQueueSnapshot(
      sourceDeviceId: chunk.sourceDeviceId,
      revision: pending.revision,
      currentPlaylistItemId: pending.currentPlaylistItemId,
      currentIndex: pending.currentIndex,
      entries: List<RemoteQueueEntry>.unmodifiable(entries),
      receivedAt: DateTime.now(),
    );
  }

  void removeDevice(String deviceId) {
    _lastCompletedRevision.remove(deviceId);
    _pending.remove(deviceId);
  }

  void clear() {
    _lastCompletedRevision.clear();
    _pending.clear();
  }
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
  static const String replySessionIdKey = 'ReplySessionId';
  static const String sourceDeviceIdKey = 'SourceDeviceId';
  static const String revisionKey = 'Revision';
  static const String currentPlaylistItemIdKey = 'CurrentPlaylistItemId';
  static const String currentIndexKey = 'CurrentIndex';
  static const String totalCountKey = 'TotalCount';
  static const String chunkIndexKey = 'ChunkIndex';
  static const String chunkCountKey = 'ChunkCount';
  static const String entriesKey = 'Entries';

  static const int maxEntriesPerChunk = 200;
  static const int maxSyncedEntries = 2000;

  static const String actionJump = 'jump';
  static const String actionRemove = 'remove';
  static const String actionReorder = 'reorder';
  static const String actionSync = 'sync';
  static const String actionUnsync = 'unsync';
  static const String actionSnapshot = 'snapshot';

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

  static bool isQueueSnapshotCommand(
    String name,
    Map<String, String> arguments,
  ) =>
      name.toLowerCase() == 'playnext' &&
      arguments[actionKey]?.toLowerCase() == actionSnapshot;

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

  static Map<String, String> syncArgs({required String replySessionId}) => {
    actionKey: actionSync,
    replySessionIdKey: replySessionId,
  };

  static Map<String, String> unsyncArgs({required String replySessionId}) => {
    actionKey: actionUnsync,
    replySessionIdKey: replySessionId,
  };

  static String _sanitizeEntryId(String id) =>
      id.replaceAll(',', '_').replaceAll(':', '_');

  static List<Map<String, String>> buildSnapshotChunks({
    required String sourceDeviceId,
    required int revision,
    required String? currentPlaylistItemId,
    required int currentIndex,
    required List<RemoteQueueEntry> entries,
  }) {
    var window = entries;
    var windowCurrentIndex =
        (currentIndex >= 0 && currentIndex < entries.length)
            ? currentIndex
            : -1;
    if (entries.length > maxSyncedEntries) {
      final anchor = windowCurrentIndex >= 0 ? windowCurrentIndex : 0;
      final start = (anchor - 500).clamp(0, entries.length - maxSyncedEntries);
      window = entries.sublist(start, start + maxSyncedEntries);
      if (windowCurrentIndex >= start &&
          windowCurrentIndex < start + maxSyncedEntries) {
        windowCurrentIndex = windowCurrentIndex - start;
      } else {
        windowCurrentIndex = -1;
      }
    }

    final sanitizedCurrentId =
        currentPlaylistItemId != null && currentPlaylistItemId.isNotEmpty
            ? _sanitizeEntryId(currentPlaylistItemId)
            : null;

    if (window.isEmpty) {
      return [
        {
          actionKey: actionSnapshot,
          sourceDeviceIdKey: sourceDeviceId,
          revisionKey: '$revision',
          if (sanitizedCurrentId != null)
            currentPlaylistItemIdKey: sanitizedCurrentId,
          currentIndexKey: '-1',
          totalCountKey: '0',
          chunkIndexKey: '0',
          chunkCountKey: '1',
          entriesKey: '',
        },
      ];
    }

    final chunkCount =
        (window.length + maxEntriesPerChunk - 1) ~/ maxEntriesPerChunk;
    final chunks = <Map<String, String>>[];
    for (var chunkIndex = 0; chunkIndex < chunkCount; chunkIndex++) {
      final start = chunkIndex * maxEntriesPerChunk;
      final end = (start + maxEntriesPerChunk).clamp(0, window.length);
      final encoded = [
        for (var i = start; i < end; i++)
          '${_sanitizeEntryId(window[i].playlistItemId)}:${window[i].itemId}',
      ].join(',');
      chunks.add({
        actionKey: actionSnapshot,
        sourceDeviceIdKey: sourceDeviceId,
        revisionKey: '$revision',
        if (sanitizedCurrentId != null)
          currentPlaylistItemIdKey: sanitizedCurrentId,
        currentIndexKey: '$windowCurrentIndex',
        totalCountKey: '${window.length}',
        chunkIndexKey: '$chunkIndex',
        chunkCountKey: '$chunkCount',
        entriesKey: encoded,
      });
    }
    return chunks;
  }

  static RemoteQueueSnapshotChunk? parseSnapshotChunk(
    Map<String, String> args,
  ) {
    if (args[actionKey]?.toLowerCase() != actionSnapshot) return null;
    final sourceDeviceId = args[sourceDeviceIdKey]?.trim() ?? '';
    if (sourceDeviceId.isEmpty) return null;
    final revision = int.tryParse(args[revisionKey] ?? '');
    final chunkIndex = int.tryParse(args[chunkIndexKey] ?? '');
    final chunkCount = int.tryParse(args[chunkCountKey] ?? '');
    if (revision == null ||
        chunkIndex == null ||
        chunkCount == null ||
        chunkCount <= 0 ||
        chunkIndex < 0 ||
        chunkIndex >= chunkCount) {
      return null;
    }

    final currentPlaylistItemId = args[currentPlaylistItemIdKey];
    final currentIndex = int.tryParse(args[currentIndexKey] ?? '') ?? -1;
    final totalCount = int.tryParse(args[totalCountKey] ?? '') ?? 0;
    final rawEntries = args[entriesKey] ?? '';
    final entries = <RemoteQueueEntry>[];

    if (rawEntries.isNotEmpty) {
      final parts = rawEntries.split(',');
      for (var i = 0; i < parts.length; i++) {
        final token = parts[i];
        final sep = token.indexOf(':');
        if (sep < 0) continue;
        final rawEntryId = token.substring(0, sep);
        final itemId = token.substring(sep + 1);
        if (itemId.isEmpty) continue;
        final entryId = rawEntryId.isNotEmpty
            ? rawEntryId
            : 'queue-$chunkIndex-$i-$itemId';
        entries.add(RemoteQueueEntry(itemId: itemId, playlistItemId: entryId));
      }
    }

    return RemoteQueueSnapshotChunk(
      sourceDeviceId: sourceDeviceId,
      revision: revision,
      currentPlaylistItemId: currentPlaylistItemId,
      currentIndex: currentIndex,
      totalCount: totalCount,
      chunkIndex: chunkIndex,
      chunkCount: chunkCount,
      entries: entries,
    );
  }

  static List<RemoteQueueEntry> parseServerNowPlayingQueue(
    Map<String, dynamic> session,
  ) {
    final seenIds = <String, int>{};
    String uniqueId(String raw) {
      final count = seenIds[raw] ?? 0;
      seenIds[raw] = count + 1;
      return count == 0 ? raw : '$raw#$count';
    }

    List<RemoteQueueEntry> parseList(dynamic rawList) {
      if (rawList is! List || rawList.isEmpty) return const [];
      final entries = <RemoteQueueEntry>[];
      for (var i = 0; i < rawList.length; i++) {
        final rawEntry = rawList[i];
        if (rawEntry is! Map) continue;
        final id = (rawEntry['Id'] ?? rawEntry['id'])?.toString() ?? '';
        if (id.isEmpty) continue;
        final rawEntryId =
            (rawEntry['PlaylistItemId'] ?? rawEntry['playlistItemId'])
                ?.toString() ??
            '';
        final entryId = uniqueId(
          rawEntryId.isNotEmpty ? rawEntryId : 'queue-$i-$id',
        );
        entries.add(RemoteQueueEntry(itemId: id, playlistItemId: entryId));
      }
      return entries;
    }

    final rawQueue = parseList(session['NowPlayingQueue']);
    if (rawQueue.isNotEmpty) return rawQueue;

    final fullItems = parseList(session['NowPlayingQueueFullItems']);
    if (fullItems.isNotEmpty) return fullItems;

    return const [];
  }

  static List<RemoteQueueEntry> parseNowPlayingQueue(
    Map<String, dynamic> session,
  ) {
    final serverQueue = parseServerNowPlayingQueue(session);
    if (serverQueue.isNotEmpty) return serverQueue;

    final nowPlaying = session['NowPlayingItem'];
    if (nowPlaying is Map) {
      final id = (nowPlaying['Id'] ?? nowPlaying['id'])?.toString() ?? '';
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

  static bool _snapshotMatchesNowPlaying(
    RemoteQueueSnapshot snapshot,
    dynamic nowPlaying,
  ) {
    if (nowPlaying is! Map) return true;
    final nowId = normalizeId(
      (nowPlaying['Id'] ?? nowPlaying['id'])?.toString() ?? '',
    );
    if (nowId.isEmpty) return true;
    if (snapshot.entries.any((e) => normalizeId(e.itemId) == nowId)) {
      return true;
    }
    return DateTime.now().difference(snapshot.receivedAt) <
        const Duration(seconds: 4);
  }

  static List<RemoteQueueEntry> resolveQueue(
    Map<String, dynamic> session, {
    RemoteQueueSnapshot? syncedSnapshot,
  }) {
    final serverQueue = parseServerNowPlayingQueue(session);
    final nowPlaying = session['NowPlayingItem'];
    if (nowPlaying is! Map && serverQueue.isEmpty) {
      return const [];
    }

    final sessionDeviceId = session['DeviceId']?.toString();
    final hasUsableSynced =
        syncedSnapshot != null &&
        syncedSnapshot.entries.isNotEmpty &&
        sessionDeviceId != null &&
        sessionDeviceId == syncedSnapshot.sourceDeviceId &&
        _snapshotMatchesNowPlaying(syncedSnapshot, nowPlaying);
    if (hasUsableSynced) {
      return syncedSnapshot.entries;
    }
    if (serverQueue.isNotEmpty) {
      return serverQueue;
    }
    return parseNowPlayingQueue(session);
  }

  static int resolveCurrentQueueIndex(
    Map<String, dynamic> session,
    List<RemoteQueueEntry> queue, {
    RemoteQueueSnapshot? syncedSnapshot,
  }) {
    if (queue.isEmpty) return -1;

    final playState = session['PlayState'];
    final playlistItemId =
        session['PlaylistItemId']?.toString() ??
        (playState is Map ? playState['PlaylistItemId']?.toString() : null);
    if (playlistItemId != null && playlistItemId.isNotEmpty) {
      final idx = queue.indexWhere((e) => e.playlistItemId == playlistItemId);
      if (idx >= 0) return idx;
    }

    if (syncedSnapshot != null && identical(queue, syncedSnapshot.entries)) {
      final syncedId = syncedSnapshot.currentPlaylistItemId;
      if (syncedId != null && syncedId.isNotEmpty) {
        final idx = queue.indexWhere((e) => e.playlistItemId == syncedId);
        if (idx >= 0) return idx;
      }
      if (syncedSnapshot.currentIndex >= 0 &&
          syncedSnapshot.currentIndex < queue.length) {
        return syncedSnapshot.currentIndex;
      }
    }

    final nowPlaying = session['NowPlayingItem'];
    final nowPlayingId =
        nowPlaying is Map
            ? (nowPlaying['Id'] ?? nowPlaying['id'])?.toString()
            : null;
    if (nowPlayingId != null && nowPlayingId.isNotEmpty) {
      final normalized = normalizeId(nowPlayingId);
      final idx = queue.indexWhere((e) => normalizeId(e.itemId) == normalized);
      if (idx >= 0) return idx;
    }

    return nowPlaying is Map ? 0 : -1;
  }
}
