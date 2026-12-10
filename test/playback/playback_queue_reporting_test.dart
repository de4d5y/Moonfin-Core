import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/data/repositories/offline_repository.dart';
import 'package:moonfin/playback/local_aware_player_service.dart';
import 'package:playback_core/playback_core.dart';
import 'package:playback_emby/playback_emby.dart';
import 'package:playback_jellyfin/playback_jellyfin.dart';
import 'package:server_core/server_core.dart';

class _RecordingPlaybackApi extends Fake implements PlaybackApi {
  final List<Map<String, dynamic>> starts = [];
  final List<Map<String, dynamic>> progresses = [];

  @override
  Future<void> reportPlaybackStart(Map<String, dynamic> info) async {
    starts.add(info);
  }

  @override
  Future<void> reportPlaybackProgress(Map<String, dynamic> info) async {
    progresses.add(info);
  }

  @override
  Future<void> reportPlaybackStopped(Map<String, dynamic> info) async {}
}

class _FakeClient extends Fake implements MediaServerClient {
  @override
  final _RecordingPlaybackApi playbackApi = _RecordingPlaybackApi();

  @override
  String? get accessToken => null;

  @override
  String get baseUrl => 'https://example.test';
}

class _FakeOfflineRepo extends Fake implements OfflineRepository {}

class _TestBackend extends Fake implements PlayerBackend {
  final positions = StreamController<Duration>.broadcast(sync: true);
  bool playing = false;
  Duration currentPosition = Duration.zero;
  Duration currentDuration = const Duration(minutes: 20);

  @override
  Duration get position => currentPosition;

  @override
  Duration get duration => currentDuration;

  @override
  Duration get buffer => Duration.zero;

  @override
  bool get isPlaying => playing;

  @override
  bool get playWhenReady => playing;

  @override
  double get playbackSpeed => 1.0;

  @override
  bool get isBuffering => false;

  @override
  Stream<Duration> get positionStream => positions.stream;

  @override
  Stream<Duration> get durationStream => const Stream<Duration>.empty();

  @override
  Stream<Duration> get bufferStream => const Stream<Duration>.empty();

  @override
  Stream<bool> get playingStream => const Stream<bool>.empty();

  @override
  Stream<bool> get bufferingStream => const Stream<bool>.empty();

  @override
  Stream<bool> get completedStream => const Stream<bool>.empty();

  @override
  Stream<Map<String, dynamic>>? get errorStream => null;

  @override
  bool get supportsRuntimeTrackSelection => false;

  @override
  bool get supportsDirectPlayAudioSwitch => false;

  @override
  bool get canRenderBitmapSubtitles => false;

  @override
  bool get requiresStartupMediaReadyCheck => false;

  @override
  bool get nativelyHandlesStartPosition => true;

  @override
  Map<String, dynamic> getDeviceProfile({
    bool useProgressiveTranscode = false,
  }) => <String, dynamic>{};

  @override
  Future<void> play(
    dynamic mediaItem, {
    Duration startPosition = Duration.zero,
  }) async {
    currentPosition = startPosition;
    playing = true;
  }

  @override
  Future<void> pause() async => playing = false;

  @override
  Future<void> resume() async => playing = true;

  @override
  Future<void> stop() async => playing = false;

  @override
  Future<void> setSubtitleRendererMode(SubtitleRendererMode mode) async {}

  @override
  Future<void> waitForTracksReady() async {}

  @override
  void dispose() {
    positions.close();
  }
}

class _TestResolver extends MediaStreamResolver {
  @override
  Future<StreamResolutionResult> resolve(
    dynamic mediaItem, {
    Map<String, dynamic>? deviceProfile,
    int? maxStreamingBitrate,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    int? startTimeTicks,
    String? mediaSourceId,
    bool pinMediaSource = false,
    bool enableDirectPlay = true,
    bool enableDirectStream = true,
    bool enableTranscoding = true,
  }) async => StreamResolutionResult(
    streamUrl: 'https://example.test/stream',
    mediaSourceId: 'source-1',
    playSessionId: 'session-1',
    playMethod: StreamPlayMethod.directPlay,
  );
}

void main() {
  test('PlaybackStartReport and PlaybackProgressReport serialize queue fields when set', () {
    const startWithoutQueue = PlaybackStartReport(itemId: 'item-1');
    expect(startWithoutQueue.toJson().containsKey('NowPlayingQueue'), isFalse);
    expect(startWithoutQueue.toJson().containsKey('PlaylistItemId'), isFalse);

    const queue = [
      NowPlayingQueueItem(id: 'item-1', playlistItemId: 'playlistItem0'),
      NowPlayingQueueItem(id: 'item-2', playlistItemId: 'playlistItem1'),
    ];
    const startWithQueue = PlaybackStartReport(
      itemId: 'item-1',
      playlistItemId: 'playlistItem0',
      nowPlayingQueue: queue,
    );
    expect(startWithQueue.toJson()['PlaylistItemId'], 'playlistItem0');
    expect(startWithQueue.toJson()['NowPlayingQueue'], [
      {'Id': 'item-1', 'PlaylistItemId': 'playlistItem0'},
      {'Id': 'item-2', 'PlaylistItemId': 'playlistItem1'},
    ]);

    const progressWithQueue = PlaybackProgressReport(
      itemId: 'item-2',
      playlistItemId: 'playlistItem1',
      nowPlayingQueue: queue,
    );
    expect(progressWithQueue.toJson()['PlaylistItemId'], 'playlistItem1');
    expect(progressWithQueue.toJson()['NowPlayingQueue'], hasLength(2));
  });

  for (final (label, buildService)
      in <(String, PlayerService Function(MediaServerClient))>[
        ('Jellyfin', PlaySessionService.new),
        ('Emby', EmbyPlaySessionService.new),
      ]) {
    test('$label service reports NowPlayingQueue and matching PlaylistItemId', () async {
      final client = _FakeClient();
      final service = buildService(client);
      final wrapped = LocalAwarePlayerService(
        service,
        _FakeOfflineRepo(),
        canReachServer: () => true,
      );
      addTearDown(wrapped.dispose);

      wrapped.updatePlaybackQueue(
        const PlaybackQueueSnapshot(
          currentPlaylistItemId: 'playlistItem1',
          entries: [
            PlaybackQueueEntry(itemId: 'ep-1', playlistItemId: 'playlistItem0'),
            PlaybackQueueEntry(itemId: 'ep-2', playlistItemId: 'playlistItem1'),
          ],
        ),
      );

      final resolution = StreamResolutionResult(
        streamUrl: 'https://example.test/stream',
        mediaSourceId: 'source-1',
        playSessionId: 'session-1',
        playMethod: StreamPlayMethod.directPlay,
      );

      await wrapped.onPlaybackStart({'Id': 'ep-2'}, resolution);
      expect(client.playbackApi.starts.single['PlaylistItemId'], 'playlistItem1');
      expect(client.playbackApi.starts.single['NowPlayingQueue'], hasLength(2));

      // Mismatched itemId must omit PlaylistItemId while keeping NowPlayingQueue.
      await wrapped.onPlaybackProgress(
        {'Id': 'ep-other'},
        resolution,
        const Duration(seconds: 5),
      );
      expect(
        client.playbackApi.progresses.single.containsKey('PlaylistItemId'),
        isFalse,
      );
      expect(
        client.playbackApi.progresses.single['NowPlayingQueue'],
        hasLength(2),
      );
    });
  }

  test('PlaybackManager pushes queue changes immediately without spurious stop-item progress', () async {
    final client = _FakeClient();
    final playService = PlaySessionService(client);
    final manager = PlaybackManager()
      ..setBackend(_TestBackend())
      ..setResolver(_TestResolver())
      ..setPlayerService(playService);
    addTearDown(manager.dispose);

    const ep1 = {'Id': 'ep-1', 'Type': 'Episode'};
    const ep2 = {'Id': 'ep-2', 'Type': 'Episode'};
    const ep3 = {'Id': 'ep-3', 'Type': 'Episode'};

    await manager.playItems(<dynamic>[ep1, ep2]);
    expect(client.playbackApi.starts, hasLength(1));
    expect(client.playbackApi.starts.single['NowPlayingQueue'], [
      {
        'Id': 'ep-1',
        'PlaylistItemId': manager.queueService.playlistItemIdAt(0),
      },
      {
        'Id': 'ep-2',
        'PlaylistItemId': manager.queueService.playlistItemIdAt(1),
      },
    ]);
    expect(client.playbackApi.progresses, isEmpty);

    manager.queueService.insertNext(ep3);
    await Future<void>.delayed(Duration.zero);

    expect(client.playbackApi.progresses, hasLength(1));
    expect(client.playbackApi.progresses.single['ItemId'], 'ep-1');
    expect(client.playbackApi.progresses.single['NowPlayingQueue'], [
      {
        'Id': 'ep-1',
        'PlaylistItemId': manager.queueService.playlistItemIdAt(0),
      },
      {
        'Id': 'ep-3',
        'PlaylistItemId': manager.queueService.playlistItemIdAt(1),
      },
      {
        'Id': 'ep-2',
        'PlaylistItemId': manager.queueService.playlistItemIdAt(2),
      },
    ]);

    manager.queueService.moveItem(2, 1);
    await Future<void>.delayed(Duration.zero);
    expect(client.playbackApi.progresses, hasLength(2));
    expect(
      (client.playbackApi.progresses.last['NowPlayingQueue'] as List)
          .map((e) => (e as Map)['Id'])
          .toList(),
      ['ep-1', 'ep-2', 'ep-3'],
    );
  });
}
