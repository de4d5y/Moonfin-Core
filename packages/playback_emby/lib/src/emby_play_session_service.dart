import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';

class EmbyPlaySessionService implements PlayerService, PlaybackQueueAware {
  final MediaServerClient _client;
  PlaybackQueueSnapshot? _queueSnapshot;

  /// The live stream id each session's start reported. Emby releases a
  /// reported stream once its session goes quiet, which covers a killed app
  /// and a stop that never arrived.
  final _reportedLiveStreamIds = Expando<String>();

  EmbyPlaySessionService(this._client);

  @override
  void updatePlaybackQueue(PlaybackQueueSnapshot? snapshot) {
    _queueSnapshot = snapshot;
  }

  ({String? playlistItemId, List<NowPlayingQueueItem>? nowPlayingQueue})
  _queueFields(String itemId) {
    final snapshot = _queueSnapshot;
    if (snapshot == null || snapshot.entries.isEmpty) {
      return (playlistItemId: null, nowPlayingQueue: null);
    }
    return (
      playlistItemId: snapshot.currentPlaylistItemIdFor(itemId),
      nowPlayingQueue: [
        for (final entry in snapshot.entries)
          NowPlayingQueueItem(
            id: entry.itemId,
            playlistItemId: entry.playlistItemId,
          ),
      ],
    );
  }

  @override
  Future<void> onPlaybackStart(
    dynamic mediaItem,
    StreamResolutionResult resolution, {
    int? positionTicks,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
  }) async {
    // A direct-played live stream is closed as soon as it starts.
    if (resolution.playMethod != StreamPlayMethod.directPlay &&
        (resolution.liveStreamId?.isNotEmpty ?? false)) {
      _reportedLiveStreamIds[resolution] = resolution.liveStreamId;
    }
    final itemId = MediaStreamResolver.extractItemId(mediaItem);
    final queue = _queueFields(itemId);
    final report = PlaybackStartReport(
      itemId: itemId,
      mediaSourceId: resolution.mediaSourceId,
      playSessionId: resolution.playSessionId,
      liveStreamId: _reportedLiveStreamIds[resolution],
      playMethod: _toPlayMethod(resolution.playMethod),
      positionTicks: positionTicks,
      audioStreamIndex: audioStreamIndex,
      subtitleStreamIndex: subtitleStreamIndex,
      playlistItemId: queue.playlistItemId,
      nowPlayingQueue: queue.nowPlayingQueue,
    );
    await _client.playbackApi.reportPlaybackStart(report.toJson());
  }

  @override
  Future<void> onPlaybackProgress(
    dynamic mediaItem,
    StreamResolutionResult resolution,
    Duration position, {
    bool isPaused = false,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    int? volumeLevel,
    bool? isMuted,
  }) async {
    final itemId = MediaStreamResolver.extractItemId(mediaItem);
    final queue = _queueFields(itemId);
    final report = PlaybackProgressReport(
      itemId: itemId,
      mediaSourceId: resolution.mediaSourceId,
      playSessionId: resolution.playSessionId,
      liveStreamId: _reportedLiveStreamIds[resolution],
      positionTicks: position.inMicroseconds * 10,
      isPaused: isPaused,
      audioStreamIndex: audioStreamIndex,
      subtitleStreamIndex: subtitleStreamIndex,
      volumeLevel: volumeLevel,
      isMuted: isMuted ?? false,
      playlistItemId: queue.playlistItemId,
      nowPlayingQueue: queue.nowPlayingQueue,
    );
    await _client.playbackApi.reportPlaybackProgress(report.toJson());
  }

  @override
  Future<void> onPlaybackStop(
    dynamic mediaItem,
    StreamResolutionResult resolution,
    Duration position, {
    bool releaseLiveStream = true,
  }) async {
    final reportedLiveStreamId = _reportedLiveStreamIds[resolution];
    final report = PlaybackStopReport(
      itemId: MediaStreamResolver.extractItemId(mediaItem),
      mediaSourceId: resolution.mediaSourceId,
      playSessionId: resolution.playSessionId,
      liveStreamId: releaseLiveStream ? reportedLiveStreamId : null,
      positionTicks: position.inMicroseconds * 10,
    );
    Object? reportError;
    StackTrace? reportStackTrace;
    try {
      if (!_isAudiobook(mediaItem)) {
        await _client.playbackApi.reportPlaybackStopped(report.toJson());
      }
    } catch (error, stackTrace) {
      reportError = error;
      reportStackTrace = stackTrace;
    }

    // A Close on top of a stop that named the stream counts out another viewer
    // of the channel.
    final liveStreamId = resolution.liveStreamId;
    if (releaseLiveStream &&
        reportedLiveStreamId == null &&
        liveStreamId != null &&
        liveStreamId.isNotEmpty) {
      try {
        await _client.playbackApi.closeLiveStream(liveStreamId);
      } catch (_) {}
    }

    if (reportError != null) {
      Error.throwWithStackTrace(reportError, reportStackTrace!);
    }
  }

  @override
  Future<void> closeLiveStream(String liveStreamId) async {
    if (liveStreamId.isEmpty) return;
    try {
      await _client.playbackApi.closeLiveStream(liveStreamId);
    } catch (_) {}
  }

  @override
  Future<void> stopTranscoding(StreamResolutionResult resolution) async {
    final playSessionId = resolution.playSessionId;
    if (playSessionId == null || playSessionId.isEmpty) return;
    try {
      await _client.playbackApi.stopActiveEncodings(
        deviceId: _client.deviceInfo.id,
        playSessionId: playSessionId,
      );
    } catch (_) {}
  }

  static PlayMethod _toPlayMethod(StreamPlayMethod method) => switch (method) {
    StreamPlayMethod.directPlay => PlayMethod.directPlay,
    StreamPlayMethod.directStream => PlayMethod.directStream,
    StreamPlayMethod.transcode => PlayMethod.transcode,
  };

  bool _isAudiobook(dynamic mediaItem) {
    if (mediaItem is Map) {
      final type = mediaItem['Type']?.toString().toLowerCase();
      final mediaType = mediaItem['MediaType']?.toString().toLowerCase();
      return type == 'audiobook' || type == 'audio_book' || mediaType == 'audiobook';
    }
    try {
      final type = mediaItem.type?.toString().toLowerCase();
      final mediaType = mediaItem.mediaType?.toString().toLowerCase();
      return type == 'audiobook' || type == 'audio_book' || mediaType == 'audiobook';
    } catch (_) {
      return false;
    }
  }

  @override
  void dispose() {}
}
