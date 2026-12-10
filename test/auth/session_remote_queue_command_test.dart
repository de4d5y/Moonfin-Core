import 'dart:async';

import 'package:flutter/material.dart' hide RepeatMode;
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/auth/repositories/server_repository.dart';
import 'package:moonfin/auth/repositories/session_repository.dart';
import 'package:moonfin/auth/repositories/user_repository.dart';
import 'package:moonfin/auth/store/authentication_preferences.dart';
import 'package:moonfin/auth/store/authentication_store.dart';
import 'package:moonfin/auth/store/credential_store.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/services/download_notification_service.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';
import 'package:moonfin/data/services/plugin_sync_service.dart';
import 'package:moonfin/data/services/remote_queue_protocol.dart';
import 'package:moonfin/data/services/socket_handler.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/navigation/destinations.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeAuthStore extends Fake implements AuthenticationStore {}

class _FakeAuthPrefs extends Fake implements AuthenticationPreferences {}

class _FakeCredentialStore extends Fake implements CredentialStore {}

class _FakeSocketHandler extends Fake implements SocketHandler {}

class _FakeServerRepository extends Fake implements ServerRepository {}

class _FakeUserRepository extends Fake implements UserRepository {}

class _FakePluginSyncService extends Fake implements PluginSyncService {}

class _FakeNotifications extends Fake implements DownloadNotificationService {
  @override
  Future<bool> showRemoteMessage({required String text, String? header}) async =>
      true;
}

class _EpisodeItemsApi extends Fake implements ItemsApi {
  @override
  Future<Map<String, dynamic>> getItem(
    String itemId, {
    String? mediaSourceId,
    String? fields,
  }) async => {
    'Id': itemId,
    'Name': 'Title $itemId',
    'Type': 'Episode',
    'MediaType': 'Video',
  };
}

class _RecordingSessionApi extends Fake implements SessionApi {
  final List<({String sessionId, String name, Map<String, String>? arguments})>
  generalCommands = [];

  @override
  Future<void> sendGeneralCommand(
    String sessionId,
    String commandName, {
    Map<String, String>? arguments,
  }) async {
    generalCommands.add((
      sessionId: sessionId,
      name: commandName,
      arguments: arguments,
    ));
  }
}

class _EpisodeClient extends Fake implements MediaServerClient {
  @override
  final ItemsApi itemsApi = _EpisodeItemsApi();

  @override
  final _RecordingSessionApi sessionApi = _RecordingSessionApi();

  @override
  DeviceInfo get deviceInfo => const DeviceInfo(
    id: 'tv-device',
    name: 'Living Room TV',
    appName: 'Moonfin',
    appVersion: 'test',
  );
}

class _EpisodeClientFactory extends Fake implements MediaServerClientFactory {
  final client = _EpisodeClient();

  @override
  MediaServerClient? getClientIfExists(String serverId) => client;
}

class _QueueRecordingManager extends Fake implements PlaybackManager {
  @override
  final QueueService queueService = QueueService();

  @override
  final PlayerState state = PlayerState();

  @override
  PlayerBackend? backend;

  final List<({List<dynamic> items, int startIndex})> playCalls = [];
  final List<int> playFromQueueCalls = [];
  int stopCalls = 0;

  @override
  Future<void> playItems(
    List<dynamic> items, {
    int startIndex = 0,
    Duration startPosition = Duration.zero,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    String? mediaSourceId,
    bool pinMediaSource = false,
    bool audioSelectionExplicit = false,
    bool subtitleSelectionExplicit = false,
    bool enableDirectPlay = true,
    bool enableDirectStream = true,
    bool enableTranscoding = true,
    bool autoPlay = true,
    bool carryTrackSelections = false,
    bool stopCurrentAsFinished = false,
  }) async {
    playCalls.add((items: items, startIndex: startIndex));
    queueService.setQueue(items, startIndex: startIndex);
  }

  @override
  Future<void> playFromQueue(int index) async {
    playFromQueueCalls.add(index);
    queueService.jumpTo(index);
  }

  @override
  Future<void> stop({bool userInitiated = true}) async {
    stopCalls++;
    queueService.clear();
  }
}

AggregatedItem _ep(String id) => AggregatedItem(
  id: id,
  serverId: 'server',
  rawData: {'Id': id, 'Name': 'Episode $id', 'Type': 'Episode'},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _QueueRecordingManager manager;

  setUp(() async {
    await GetIt.instance.reset();
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();

    manager = _QueueRecordingManager();
    GetIt.instance
      ..registerSingleton<PlaybackManager>(manager)
      ..registerSingleton<UserPreferences>(UserPreferences(store))
      ..registerSingleton<DownloadNotificationService>(_FakeNotifications());
  });

  tearDown(() async {
    manager.queueService.dispose();
    await GetIt.instance.reset();
  });

  Future<GoRouter> mountRouter(WidgetTester tester) async {
    final router = GoRouter(
      initialLocation: Destinations.home,
      routes: [
        for (final path in [
          Destinations.home,
          Destinations.search,
          Destinations.videoPlayer,
          Destinations.audioPlayer,
          Destinations.liveTvPlayer,
        ])
          GoRoute(path: path, builder: (_, _) => Text(path)),
      ],
    );
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.pumpAndSettle();
    return router;
  }

  SessionRepository createReceiver(
    GoRouter router, {
    _EpisodeClientFactory? clients,
  }) => SessionRepository(
    _FakeAuthStore(),
    _FakeAuthPrefs(),
    _FakeCredentialStore(),
    clients ?? _EpisodeClientFactory(),
    _FakeSocketHandler(),
    _FakeServerRepository(),
    _FakeUserRepository(),
    _FakePluginSyncService(),
    router: router,
  )..setActiveSessionForTest('server', 'user');

  testWidgets('PlayMessage PlayNext inserts next when active queue exists', (
    tester,
  ) async {
    final router = await mountRouter(tester);
    final receiver = createReceiver(router);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      receiver.dispose();
      router.dispose();
    });

    manager.queueService.setQueue([_ep('ep-1'), _ep('ep-2')], startIndex: 0);
    final originalCurrentId = manager.queueService.currentPlaylistItemId;

    await receiver.handleRemoteCommandForTest(
      const PlayMessage(
        itemIds: ['ep-next'],
        playCommand: 'PlayNext',
      ),
    );

    expect(
      manager.queueService.items.map((e) => (e as AggregatedItem).id).toList(),
      ['ep-1', 'ep-next', 'ep-2'],
    );
    expect(manager.queueService.currentIndex, 0);
    expect(manager.queueService.currentPlaylistItemId, originalCurrentId);
    expect(manager.playCalls, isEmpty);
  });

  testWidgets('PlayMessage PlayNext starts playback when receiver is idle', (
    tester,
  ) async {
    final router = await mountRouter(tester);
    final receiver = createReceiver(router);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      receiver.dispose();
      router.dispose();
    });

    await receiver.handleRemoteCommandForTest(
      const PlayMessage(
        itemIds: ['ep-idle'],
        playCommand: 'PlayNext',
      ),
    );
    await tester.pumpAndSettle();

    expect(manager.playCalls, hasLength(1));
    expect(
      manager.playCalls.single.items
          .map((e) => (e as AggregatedItem).id)
          .toList(),
      ['ep-idle'],
    );
    expect(manager.queueService.currentIndex, 0);
    expect(router.state.uri.path, Destinations.videoPlayer);
  });

  testWidgets('GeneralCommand PlayNext jump calls playFromQueue by PlaylistItemId', (
    tester,
  ) async {
    final router = await mountRouter(tester);
    final receiver = createReceiver(router);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      receiver.dispose();
      router.dispose();
    });

    manager.queueService.setQueue(
      [_ep('ep-1'), _ep('ep-2'), _ep('ep-1')],
      startIndex: 0,
    );
    final thirdId = manager.queueService.playlistItemIdAt(2)!;

    await receiver.handleRemoteCommandForTest(
      GeneralCommandMessage(
        name: RemoteQueueProtocol.commandName,
        arguments: RemoteQueueProtocol.jumpArgs(
          playlistItemId: thirdId,
          index: 2,
        ),
      ),
    );

    expect(manager.playFromQueueCalls, [2]);
    expect(manager.queueService.currentIndex, 2);
    expect(manager.queueService.currentPlaylistItemId, thirdId);
  });

  testWidgets('GeneralCommand PlayNext remove handles non-current, current, and last item', (
    tester,
  ) async {
    final router = await mountRouter(tester);
    final receiver = createReceiver(router);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      receiver.dispose();
      router.dispose();
    });

    manager.queueService.setQueue(
      [_ep('ep-0'), _ep('ep-1'), _ep('ep-2')],
      startIndex: 0,
    );
    final id0 = manager.queueService.playlistItemIdAt(0)!;
    final id1 = manager.queueService.playlistItemIdAt(1)!;
    final id2 = manager.queueService.playlistItemIdAt(2)!;

    // 1) Remove non-current item.
    await receiver.handleRemoteCommandForTest(
      GeneralCommandMessage(
        name: RemoteQueueProtocol.commandName,
        arguments: RemoteQueueProtocol.removeArgs(
          playlistItemId: id2,
          index: 2,
        ),
      ),
    );
    expect(manager.playFromQueueCalls, isEmpty);
    expect(manager.stopCalls, 0);
    expect(
      manager.queueService.entryIds,
      [id0, id1],
    );

    // 2) Remove current item when another item follows -> advances then removes old entry.
    await receiver.handleRemoteCommandForTest(
      GeneralCommandMessage(
        name: RemoteQueueProtocol.commandName,
        arguments: RemoteQueueProtocol.removeArgs(
          playlistItemId: id0,
          index: 0,
        ),
      ),
    );
    expect(manager.playFromQueueCalls, [1]);
    expect(manager.queueService.currentIndex, 0);
    expect(manager.queueService.currentPlaylistItemId, id1);
    expect(manager.queueService.entryIds, [id1]);

    // 3) Remove last remaining item -> stops playback.
    await receiver.handleRemoteCommandForTest(
      GeneralCommandMessage(
        name: RemoteQueueProtocol.commandName,
        arguments: RemoteQueueProtocol.removeArgs(
          playlistItemId: id1,
          index: 0,
        ),
      ),
    );
    expect(manager.stopCalls, 1);
    expect(manager.queueService.items, isEmpty);
  });

  testWidgets('GeneralCommand PlayNext remove wraps to index 0 only under RepeatMode.repeatAll', (
    tester,
  ) async {
    final router = await mountRouter(tester);
    final receiver = createReceiver(router);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      receiver.dispose();
      router.dispose();
    });

    manager.queueService.setQueue([_ep('ep-0'), _ep('ep-1')], startIndex: 1);
    final id0 = manager.queueService.playlistItemIdAt(0)!;
    final id1 = manager.queueService.playlistItemIdAt(1)!;
    manager.queueService.toggleRepeat();
    expect(manager.queueService.repeatMode, RepeatMode.repeatAll);

    await receiver.handleRemoteCommandForTest(
      GeneralCommandMessage(
        name: RemoteQueueProtocol.commandName,
        arguments: RemoteQueueProtocol.removeArgs(
          playlistItemId: id1,
          index: 1,
        ),
      ),
    );
    expect(manager.playFromQueueCalls, [0]);
    expect(manager.stopCalls, 0);
    expect(manager.queueService.entryIds, [id0]);
    expect(manager.queueService.currentIndex, 0);
  });

  testWidgets('GeneralCommand PlayNext reorder moves item and keeps playing entry active', (
    tester,
  ) async {
    final router = await mountRouter(tester);
    final receiver = createReceiver(router);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      receiver.dispose();
      router.dispose();
    });

    manager.queueService.setQueue(
      [_ep('ep-0'), _ep('ep-1'), _ep('ep-2')],
      startIndex: 0,
    );
    final id0 = manager.queueService.playlistItemIdAt(0)!;
    final id1 = manager.queueService.playlistItemIdAt(1)!;
    final id2 = manager.queueService.playlistItemIdAt(2)!;

    await receiver.handleRemoteCommandForTest(
      GeneralCommandMessage(
        name: RemoteQueueProtocol.commandName,
        arguments: RemoteQueueProtocol.reorderArgs(
          playlistItemId: id2,
          index: 2,
          targetIndex: 0,
        ),
      ),
    );

    expect(manager.queueService.entryIds, [id2, id0, id1]);
    expect(manager.queueService.currentIndex, 1);
    expect(manager.queueService.currentPlaylistItemId, id0);
  });

  testWidgets('stale PlaylistItemId on jump, remove, and reorder is ignored', (
    tester,
  ) async {
    final router = await mountRouter(tester);
    final receiver = createReceiver(router);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      receiver.dispose();
      router.dispose();
    });

    manager.queueService.setQueue([_ep('ep-0'), _ep('ep-1')], startIndex: 0);
    final initialIds = List<String>.of(manager.queueService.entryIds);

    await receiver.handleRemoteCommandForTest(
      GeneralCommandMessage(
        name: RemoteQueueProtocol.commandName,
        arguments: RemoteQueueProtocol.jumpArgs(
          playlistItemId: 'playlistItem999',
          index: 1,
        ),
      ),
    );
    await receiver.handleRemoteCommandForTest(
      GeneralCommandMessage(
        name: RemoteQueueProtocol.commandName,
        arguments: RemoteQueueProtocol.removeArgs(
          playlistItemId: 'playlistItem999',
          index: 1,
        ),
      ),
    );
    await receiver.handleRemoteCommandForTest(
      GeneralCommandMessage(
        name: RemoteQueueProtocol.commandName,
        arguments: RemoteQueueProtocol.reorderArgs(
          playlistItemId: 'playlistItem999',
          index: 1,
          targetIndex: 0,
        ),
      ),
    );

    expect(manager.playFromQueueCalls, isEmpty);
    expect(manager.stopCalls, 0);
    expect(manager.queueService.entryIds, initialIds);
    expect(manager.queueService.currentIndex, 0);
  });

  testWidgets('standard GeneralCommand PlayNext with ItemIds inserts items in order', (
    tester,
  ) async {
    final router = await mountRouter(tester);
    final receiver = createReceiver(router);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      receiver.dispose();
      router.dispose();
    });

    manager.queueService.setQueue([_ep('ep-0'), _ep('ep-3')], startIndex: 0);

    await receiver.handleRemoteCommandForTest(
      const GeneralCommandMessage(
        name: 'PlayNext',
        arguments: {'ItemIds': 'ep-a, ep-b'},
      ),
    );

    expect(
      manager.queueService.items.map((e) => (e as AggregatedItem).id).toList(),
      ['ep-0', 'ep-a', 'ep-b', 'ep-3'],
    );
    expect(manager.queueService.currentIndex, 0);
  });

  testWidgets('queue sync pushes immediate snapshot, broadcasts updates with increasing revision, and stops on unsync', (
    tester,
  ) async {
    final router = await mountRouter(tester);
    final clients = _EpisodeClientFactory();
    final receiver = createReceiver(router, clients: clients);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      receiver.dispose();
      router.dispose();
    });

    manager.queueService.setQueue(
      [_ep('ep-0'), _ep('ep-1'), _ep('ep-2')],
      startIndex: 1,
    );
    final id1 = manager.queueService.currentPlaylistItemId!;

    await receiver.handleRemoteCommandForTest(
      GeneralCommandMessage(
        name: RemoteQueueProtocol.commandName,
        arguments: RemoteQueueProtocol.syncArgs(replySessionId: 'phone-session'),
      ),
    );

    final commands = clients.client.sessionApi.generalCommands;
    expect(commands, hasLength(1));
    expect(commands.single.sessionId, 'phone-session');
    expect(commands.single.name, RemoteQueueProtocol.commandName);

    final assembler = RemoteQueueSnapshotAssembler();
    final firstChunk = RemoteQueueProtocol.parseSnapshotChunk(
      commands.single.arguments!,
    )!;
    final firstSnapshot = assembler.addChunk(firstChunk)!;
    expect(firstSnapshot.sourceDeviceId, 'tv-device');
    expect(firstSnapshot.currentPlaylistItemId, id1);
    expect(firstSnapshot.currentIndex, 1);
    expect(
      firstSnapshot.entries.map((e) => e.itemId).toList(),
      ['ep-0', 'ep-1', 'ep-2'],
    );

    // Mutate queue while phone is subscribed -> debounced broadcast fires.
    manager.queueService.insertNext(_ep('ep-next'));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump();

    expect(commands, hasLength(2));
    final secondChunk = RemoteQueueProtocol.parseSnapshotChunk(
      commands.last.arguments!,
    )!;
    final secondSnapshot = assembler.addChunk(secondChunk)!;
    expect(secondSnapshot.revision, greaterThan(firstSnapshot.revision));
    expect(
      secondSnapshot.entries.map((e) => e.itemId).toList(),
      ['ep-0', 'ep-1', 'ep-next', 'ep-2'],
    );
    expect(secondSnapshot.currentPlaylistItemId, id1);

    // Unsync stops subsequent queue change broadcasts.
    await receiver.handleRemoteCommandForTest(
      GeneralCommandMessage(
        name: RemoteQueueProtocol.commandName,
        arguments: RemoteQueueProtocol.unsyncArgs(
          replySessionId: 'phone-session',
        ),
      ),
    );
    manager.queueService.removeAt(2);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump();
    expect(commands, hasLength(2));
  });

  testWidgets('incoming snapshot command is ignored on receiver', (tester) async {
    final router = await mountRouter(tester);
    final clients = _EpisodeClientFactory();
    final receiver = createReceiver(router, clients: clients);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      receiver.dispose();
      router.dispose();
    });

    final chunks = RemoteQueueProtocol.buildSnapshotChunks(
      sourceDeviceId: 'tv-device',
      revision: 1,
      currentPlaylistItemId: 'playlistItem0',
      currentIndex: 0,
      entries: const [
        RemoteQueueEntry(itemId: 'ep-1', playlistItemId: 'playlistItem0'),
      ],
    );

    await receiver.handleRemoteCommandForTest(
      GeneralCommandMessage(
        name: RemoteQueueProtocol.commandName,
        arguments: chunks.single,
      ),
    );

    expect(manager.playCalls, isEmpty);
    expect(manager.playFromQueueCalls, isEmpty);
    expect(manager.stopCalls, 0);
    expect(clients.client.sessionApi.generalCommands, isEmpty);
  });

  test('multi-chunk snapshot encodes and reassembles cleanly even out of order', () {
    final entries = [
      for (var i = 0; i < 250; i++)
        RemoteQueueEntry(itemId: 'ep-$i', playlistItemId: 'playlistItem$i'),
    ];
    final chunks = RemoteQueueProtocol.buildSnapshotChunks(
      sourceDeviceId: 'tv-device',
      revision: 42,
      currentPlaylistItemId: 'playlistItem205',
      currentIndex: 205,
      entries: entries,
    );
    expect(chunks, hasLength(2));

    final assembler = RemoteQueueSnapshotAssembler();
    expect(
      assembler.addChunk(RemoteQueueProtocol.parseSnapshotChunk(chunks[1])!),
      isNull,
    );
    final assembled = assembler.addChunk(
      RemoteQueueProtocol.parseSnapshotChunk(chunks[0])!,
    )!;

    expect(assembled.entries, entries);
    expect(assembled.currentIndex, 205);
    expect(assembled.currentPlaylistItemId, 'playlistItem205');
  });

  testWidgets(
    'actionSync with TargetSessionId and ReplySessionIds pushes SourceSessionId to all reply sessions and unsyncs all',
    (tester) async {
      final router = await mountRouter(tester);
      final clients = _EpisodeClientFactory();
      final receiver = createReceiver(router, clients: clients);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        receiver.dispose();
        router.dispose();
      });

      manager.queueService.setQueue(
        [_ep('ep-0'), _ep('ep-1'), _ep('ep-2')],
        startIndex: 1,
      );

      await receiver.handleRemoteCommandForTest(
        GeneralCommandMessage(
          name: RemoteQueueProtocol.commandName,
          arguments: RemoteQueueProtocol.syncArgs(
            replySessionId: 'phone-ws',
            replySessionIds: const ['phone-ws', 'phone-http'],
            targetSessionId: 'tv-1',
          ),
        ),
      );

      final commands = clients.client.sessionApi.generalCommands;
      expect(commands, hasLength(2));
      expect(
        commands.map((cmd) => cmd.sessionId).toList(),
        ['phone-ws', 'phone-http'],
      );

      for (final cmd in commands) {
        expect(cmd.name, RemoteQueueProtocol.commandName);
        expect(
          cmd.arguments?[RemoteQueueProtocol.sourceSessionIdKey],
          'tv-1',
        );
        final chunk = RemoteQueueProtocol.parseSnapshotChunk(cmd.arguments!)!;
        final snapshot = RemoteQueueSnapshotAssembler().addChunk(chunk)!;
        expect(snapshot.sourceSessionId, 'tv-1');
        expect(
          snapshot.entries.map((e) => e.itemId).toList(),
          ['ep-0', 'ep-1', 'ep-2'],
        );
      }

      await receiver.handleRemoteCommandForTest(
        GeneralCommandMessage(
          name: RemoteQueueProtocol.commandName,
          arguments: RemoteQueueProtocol.unsyncArgs(
            replySessionId: 'phone-ws',
            replySessionIds: const ['phone-ws', 'phone-http'],
          ),
        ),
      );

      manager.queueService.insertNext(_ep('ep-next'));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump();
      expect(commands, hasLength(2));
    },
  );
}
