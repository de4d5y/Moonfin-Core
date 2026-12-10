import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/auth/models/user.dart';
import 'package:moonfin/auth/repositories/user_repository.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/repositories/item_mutation_repository.dart';
import 'package:moonfin/data/services/cast/cast_service.dart';
import 'package:moonfin/data/services/cast/cast_target.dart';
import 'package:moonfin/data/services/remote_control_session_service.dart';
import 'package:moonfin/data/services/socket_handler.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/widgets/focus/context_action.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockClient extends Mock implements MediaServerClient {}

class _MockMutations extends Mock implements ItemMutationRepository {}

class _Api extends Fake implements SessionApi {
  List<Map<String, dynamic>> sessions = [];
  final List<({String sessionId, String playCommand, List<String> itemIds})>
  playCommands = [];

  @override
  Future<List<Map<String, dynamic>>> getSessions({
    String? controllableByUserId,
    int? activeWithinSeconds,
  }) async => List<Map<String, dynamic>>.of(sessions);

  @override
  Future<void> sendPlayCommand(
    String sessionId, {
    required String playCommand,
    required List<String> itemIds,
    int? startPositionTicks,
    String? mediaSourceId,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    int? startIndex,
  }) async {
    playCommands.add((
      sessionId: sessionId,
      playCommand: playCommand,
      itemIds: itemIds,
    ));
  }
}

class _Socket extends Fake implements SocketHandler {
  final controller = StreamController<ServerWebSocketMessage>.broadcast(
    sync: true,
  );

  @override
  Stream<ServerWebSocketMessage> get events => controller.stream;
}

class _CastService extends Fake implements CastService {
  @override
  final ValueNotifier<CastTargetKind?> activeKindNotifier = ValueNotifier(null);

  @override
  final ValueNotifier<CastTarget?> activeTargetNotifier = ValueNotifier(null);
}

class _QueuePlaybackManager extends Fake implements PlaybackManager {
  @override
  final QueueService queueService = QueueService();
}

AggregatedItem _item(
  String type, {
  String id = 'item-1',
  String name = 'Something',
}) => AggregatedItem(
  id: id,
  serverId: 'server-1',
  rawData: {'Id': id, 'Type': type, 'Name': name},
);

Map<String, dynamic> _tvSession(
  String id, {
  required String deviceName,
}) => {
  'Id': id,
  'DeviceId': 'device-$id',
  'DeviceName': deviceName,
  'Client': 'Moonfin for Android TV',
  'SupportsMediaControl': true,
  'NowPlayingItem': const {'Id': 'now-1', 'Name': 'Pilot', 'Type': 'Episode'},
  'PlayState': const {'IsPaused': false, 'PlaylistItemId': 'playlistItem0'},
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Api api;
  late _MockClient client;
  late _Socket socket;
  late _CastService cast;
  late RemoteControlSessionService remoteSessions;

  setUp(() async {
    await GetIt.instance.reset();
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();

    api = _Api();
    socket = _Socket();
    cast = _CastService();
    client = _MockClient();
    when(() => client.serverType).thenReturn(ServerType.jellyfin);
    when(() => client.sessionApi).thenReturn(api);
    when(() => client.userId).thenReturn('u1');
    when(() => client.accessToken).thenReturn('token');
    when(() => client.baseUrl).thenReturn('https://server.test');
    when(() => client.deviceInfo).thenReturn(
      const DeviceInfo(
        id: 'phone',
        name: 'Phone',
        appName: 'Moonfin',
        appVersion: 'test',
      ),
    );

    final users = UserRepository()
      ..setCurrentUser(
        PrivateUser(
          id: 'u1',
          name: 'Test',
          serverId: 'server-1',
          accessToken: 'token',
          lastUsed: DateTime(2026),
        ),
      );

    remoteSessions = RemoteControlSessionService(
      socketHandler: socket,
      castService: cast,
      activeClient: () => client,
    );

    GetIt.instance
      ..registerSingleton<MediaServerClient>(client)
      ..registerSingleton<UserRepository>(users)
      ..registerSingleton<UserPreferences>(UserPreferences(store))
      ..registerSingleton<ItemMutationRepository>(_MockMutations())
      ..registerSingleton<RemoteControlSessionService>(remoteSessions);
  });

  tearDown(() async {
    remoteSessions.dispose();
    cast.activeKindNotifier.dispose();
    cast.activeTargetNotifier.dispose();
    await socket.controller.close();
    await GetIt.instance.reset();
  });

  Future<List<ItemContextAction>> buildActions(
    WidgetTester tester,
    AggregatedItem item,
  ) async {
    late List<ItemContextAction> actions;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: Scaffold(
          body: Builder(
            builder: (context) {
              actions = contextActionsFor(context, item);
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    return actions;
  }

  testWidgets(
    'includes Play Next right after Play for directly playable types only when remote session is active',
    (tester) async {
      api.sessions = [_tvSession('tv-1', deviceName: 'Living Room TV')];
      socket.controller.add(SessionsMessage(api.sessions));

      for (final type in ['Episode', 'Movie', 'Audio', 'MusicVideo', 'Video']) {
        final actions = await buildActions(tester, _item(type));
        expect(
          actions[0].label,
          'Play',
          reason: '$type should keep Play as its primary action',
        );
        expect(
          actions[1].label,
          'Play Next',
          reason: '$type should place Play Next immediately after Play',
        );
      }

      for (final type in [
        'Series',
        'Season',
        'BoxSet',
        'MusicAlbum',
        'Person',
      ]) {
        final actions = await buildActions(tester, _item(type));
        expect(
          actions.map((a) => a.label),
          isNot(contains('Play Next')),
          reason: '$type is not directly playable so Play Next must be omitted',
        );
      }
    },
  );

  testWidgets('selecting Play Next with one active remote session sends PlayNext and shows SnackBar', (
    tester,
  ) async {
    api.sessions = [_tvSession('tv-1', deviceName: 'Living Room TV')];
    socket.controller.add(SessionsMessage(api.sessions));

    final ep = _item('Episode', id: 'ep-42', name: 'Episode 42');
    final actions = await buildActions(tester, ep);
    final playNext = actions.firstWhere((a) => a.label == 'Play Next');

    await playNext.onSelect();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();

    expect(api.playCommands, hasLength(1));
    expect(api.playCommands.single.sessionId, 'tv-1');
    expect(api.playCommands.single.playCommand, 'PlayNext');
    expect(api.playCommands.single.itemIds, ['ep-42']);
    expect(
      find.text('Up Next · Living Room TV: Episode 42'),
      findsOneWidget,
    );
  });

  testWidgets('selecting Play Next with multiple active remote sessions opens picker and remembers choice', (
    tester,
  ) async {
    api.sessions = [
      _tvSession('tv-1', deviceName: 'Living Room TV'),
      _tvSession('tv-2', deviceName: 'Bedroom TV'),
    ];
    socket.controller.add(SessionsMessage(api.sessions));

    final ep = _item('Episode', id: 'ep-42', name: 'Episode 42');
    final actions = await buildActions(tester, ep);
    final playNext = actions.firstWhere((a) => a.label == 'Play Next');

    final actionFuture = playNext.onSelect();
    await tester.pumpAndSettle();

    expect(find.text('Remote Control'), findsOneWidget);
    expect(find.text('Living Room TV'), findsOneWidget);
    expect(find.text('Bedroom TV'), findsOneWidget);

    await tester.tap(find.text('Bedroom TV'));
    await actionFuture;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();

    expect(api.playCommands, hasLength(1));
    expect(api.playCommands.single.sessionId, 'tv-2');
    expect(api.playCommands.single.playCommand, 'PlayNext');
    expect(api.playCommands.single.itemIds, ['ep-42']);
    expect(remoteSessions.selectedSessionId, 'tv-2');
    expect(find.text('Up Next · Bedroom TV: Episode 42'), findsOneWidget);
  });

  testWidgets('falls back to local PlaybackManager.queueService.insertNext when no remote session is active', (
    tester,
  ) async {
    final manager = _QueuePlaybackManager();
    addTearDown(manager.queueService.dispose);
    GetIt.instance.registerSingleton<PlaybackManager>(manager);

    final ep0 = _item('Episode', id: 'ep-0', name: 'Pilot');
    final ep2 = _item('Episode', id: 'ep-2', name: 'Finale');
    manager.queueService.setQueue([ep0, ep2], startIndex: 0);

    final inserted = _item('Episode', id: 'ep-next', name: 'Detour');
    final actions = await buildActions(tester, inserted);
    final playNext = actions.firstWhere((a) => a.label == 'Play Next');

    await playNext.onSelect();
    await tester.pumpAndSettle();

    expect(api.playCommands, isEmpty);
    expect(
      manager.queueService.items.map((e) => (e as AggregatedItem).id).toList(),
      ['ep-0', 'ep-next', 'ep-2'],
    );
    expect(find.text('Up Next: Detour'), findsOneWidget);
  });

  testWidgets('omits Play Next when neither remote session nor local playback queue is active', (
    tester,
  ) async {
    final manager = _QueuePlaybackManager();
    addTearDown(manager.queueService.dispose);
    GetIt.instance.registerSingleton<PlaybackManager>(manager);

    final actions = await buildActions(tester, _item('Episode', id: 'ep-1'));
    expect(actions.map((a) => a.label), isNot(contains('Play Next')));
  });
}
