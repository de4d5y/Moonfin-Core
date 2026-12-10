import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/data/services/cast/cast_service.dart';
import 'package:moonfin/data/services/cast/cast_target.dart';
import 'package:moonfin/data/services/remote_control_session_service.dart';
import 'package:moonfin/data/services/remote_queue_protocol.dart';
import 'package:moonfin/data/services/socket_handler.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/ui/widgets/remote_control_dialog.dart';
import 'package:server_core/server_core.dart';

class _Api extends Fake implements SessionApi {
  List<Map<String, dynamic>> sessions = [];
  List<Map<String, dynamic>>? controllableSessions;
  List<Map<String, dynamic>>? unfilteredSessions;
  bool failGeneralCommands = false;

  final List<({String sessionId, String name, Map<String, String>? arguments})>
  generalCommands = [];
  final List<
    ({
      String sessionId,
      String playCommand,
      List<String> itemIds,
      int? startIndex,
    })
  >
  playCommands = [];

  @override
  Future<List<Map<String, dynamic>>> getSessions({
    String? controllableByUserId,
    int? activeWithinSeconds,
  }) async {
    if (controllableByUserId != null && controllableSessions != null) {
      return List<Map<String, dynamic>>.of(controllableSessions!);
    }
    if (controllableByUserId == null && unfilteredSessions != null) {
      return List<Map<String, dynamic>>.of(unfilteredSessions!);
    }
    return List<Map<String, dynamic>>.of(sessions);
  }

  @override
  Future<void> sendGeneralCommand(
    String id,
    String name, {
    Map<String, String>? arguments,
  }) async {
    generalCommands.add((sessionId: id, name: name, arguments: arguments));
    if (failGeneralCommands) {
      throw StateError('Command rejected');
    }
  }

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
      startIndex: startIndex,
    ));
  }
}

class _MockItemsApi extends Mock implements ItemsApi {}

class _Client extends Fake implements MediaServerClient {
  _Client(this.sessionApi, this.itemsApi);

  @override
  final SessionApi sessionApi;

  @override
  final ItemsApi itemsApi;

  @override
  String get userId => 'user';

  @override
  DeviceInfo get deviceInfo => const DeviceInfo(
    id: 'phone',
    name: 'Phone',
    appName: 'Moonfin',
    appVersion: 'test',
  );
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

void main() {
  late _Api api;
  late _MockItemsApi itemsApi;
  late _Socket socket;

  setUp(() {
    api = _Api();
    itemsApi = _MockItemsApi();
    socket = _Socket();
    when(
      () => itemsApi.getItems(
        ids: any(named: 'ids'),
        fields: any(named: 'fields'),
        enableUserData: any(named: 'enableUserData'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
      ),
    ).thenAnswer(
      (_) async => <String, dynamic>{
        'Items': [
          {
            'Id': 'ep-1',
            'Name': 'First Episode',
            'Type': 'Episode',
            'SeriesName': 'Show',
            'ParentIndexNumber': 1,
            'IndexNumber': 1,
          },
          {
            'Id': 'ep-2',
            'Name': 'Second Episode',
            'Type': 'Episode',
            'SeriesName': 'Show',
            'ParentIndexNumber': 1,
            'IndexNumber': 2,
          },
          {
            'Id': 'ep-3',
            'Name': 'Third Episode',
            'Type': 'Episode',
            'SeriesName': 'Show',
            'ParentIndexNumber': 1,
            'IndexNumber': 3,
          },
        ],
      },
    );

    GetIt.instance.registerSingleton<MediaServerClient>(_Client(api, itemsApi));
    GetIt.instance.registerSingleton<SocketHandler>(socket);
  });

  tearDown(() async {
    await socket.controller.close();
    await GetIt.instance.reset();
  });

  Map<String, dynamic> moonfinSession({
    String id = 'tv-1',
    String nowPlayingItemId = 'ep-1',
    String nowPlayingName = 'First Episode',
    String playlistItemId = 'playlistItem0',
    List<Map<String, String>>? queue,
  }) => {
    'Id': id,
    'DeviceId': 'device-$id',
    'DeviceName': 'Living Room TV',
    'Client': 'Moonfin for Android TV',
    'SupportsMediaControl': true,
    'SupportedCommands': const [
      'MoveUp',
      'MoveDown',
      'MoveLeft',
      'MoveRight',
      'Select',
      'Back',
      'PlayNext',
    ],
    'NowPlayingItem': {
      'Id': nowPlayingItemId,
      'Name': nowPlayingName,
      'Type': 'Episode',
      'SeriesName': 'Show',
      'ParentIndexNumber': 1,
      'IndexNumber': 1,
      'RunTimeTicks': 12000000000,
    },
    'PlayState': {
      'IsPaused': false,
      'PositionTicks': 3000000000,
      'PlaylistItemId': playlistItemId,
    },
    'NowPlayingQueue': queue ??
        const [
          {'Id': 'ep-1', 'PlaylistItemId': 'playlistItem0'},
          {'Id': 'ep-2', 'PlaylistItemId': 'playlistItem1'},
          {'Id': 'ep-3', 'PlaylistItemId': 'playlistItem2'},
        ],
  };

  Future<void> openDialog(
    WidgetTester tester, {
    String? initialSessionId = 'tv-1',
    bool initialShowQueue = false,
  }) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showRemoteControlDialog(
                context,
                initialSessionId: initialSessionId,
                initialShowQueue: initialShowQueue,
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  Future<void> closeDialog(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  }

  testWidgets('displays hydrated full queue and matches active entry by PlaylistItemId', (
    tester,
  ) async {
    api.sessions = [
      moonfinSession(
        nowPlayingItemId: 'ep-1',
        playlistItemId: 'playlistItem2',
        queue: const [
          {'Id': 'ep-1', 'PlaylistItemId': 'playlistItem0'},
          {'Id': 'ep-2', 'PlaylistItemId': 'playlistItem1'},
          {'Id': 'ep-1', 'PlaylistItemId': 'playlistItem2'},
        ],
      ),
    ];

    await openDialog(tester, initialShowQueue: true);

    expect(find.text('Second Episode'), findsOneWidget);
    expect(find.text('Show · S1 E2'), findsOneWidget);
    expect(find.byKey(const ValueKey('playlistItem0')), findsOneWidget);
    expect(find.byKey(const ValueKey('playlistItem1')), findsOneWidget);
    expect(find.byKey(const ValueKey('playlistItem2')), findsOneWidget);

    // Duplicate item ep-1 highlights playlistItem2, not playlistItem0.
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('playlistItem2')),
        matching: find.byIcon(Icons.equalizer_rounded),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('playlistItem0')),
        matching: find.byIcon(Icons.equalizer_rounded),
      ),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('queue-remove-playlistItem0')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('queue-remove-playlistItem2')),
      findsNothing,
    );

    await closeDialog(tester);
  });

  testWidgets('preview card on Remote tab shows Up Next and opens Queue tab', (
    tester,
  ) async {
    api.sessions = [moonfinSession()];

    await openDialog(tester, initialShowQueue: false);

    final preview = find.byKey(const ValueKey('remote-open-queue'));
    expect(preview, findsOneWidget);
    expect(
      find.descendant(
        of: preview,
        matching: find.text('Playback queue · 1 / 3'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: preview,
        matching: find.text('Up Next: Second Episode'),
      ),
      findsOneWidget,
    );

    await tester.ensureVisible(preview);
    await tester.tap(preview);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('playlistItem1')), findsOneWidget);
    expect(find.text('Third Episode'), findsOneWidget);

    await closeDialog(tester);
  });

  testWidgets('tapping queue item sends jump on Moonfin and PlayNow fallback on non-Moonfin', (
    tester,
  ) async {
    api.sessions = [moonfinSession()];
    await openDialog(tester, initialShowQueue: true);

    await tester.tap(find.byKey(const ValueKey('playlistItem1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    expect(api.generalCommands, hasLength(1));
    expect(api.generalCommands.single.sessionId, 'tv-1');
    expect(api.generalCommands.single.name, RemoteQueueProtocol.commandName);
    expect(
      api.generalCommands.single.arguments,
      RemoteQueueProtocol.jumpArgs(playlistItemId: 'playlistItem1', index: 1),
    );
    await closeDialog(tester);

    // Non-Moonfin session falls back to PlayNow with startIndex.
    api.generalCommands.clear();
    api.sessions = [
      {
        'Id': 'other-client',
        'DeviceId': 'dev-other',
        'DeviceName': 'Web Browser',
        'Client': 'Jellyfin Web',
        'SupportsMediaControl': true,
        'SupportedCommands': const ['MoveUp'],
        'NowPlayingItem': {
          'Id': 'ep-1',
          'Name': 'First Episode',
          'Type': 'Episode',
        },
        'PlayState': {'IsPaused': false, 'PlaylistItemId': 'playlistItem0'},
        'NowPlayingQueue': const [
          {'Id': 'ep-1', 'PlaylistItemId': 'playlistItem0'},
          {'Id': 'ep-2', 'PlaylistItemId': 'playlistItem1'},
        ],
      },
    ];
    await openDialog(
      tester,
      initialSessionId: 'other-client',
      initialShowQueue: true,
    );

    expect(find.byKey(const ValueKey('queue-remove-playlistItem1')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('playlistItem1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    expect(api.generalCommands, isEmpty);
    expect(api.playCommands, hasLength(1));
    expect(api.playCommands.single.sessionId, 'other-client');
    expect(api.playCommands.single.playCommand, 'PlayNow');
    expect(api.playCommands.single.itemIds, ['ep-1', 'ep-2']);
    expect(api.playCommands.single.startIndex, 1);

    await closeDialog(tester);
  });

  testWidgets('removing queue item updates optimistically and rolls back with error on failure', (
    tester,
  ) async {
    api.sessions = [moonfinSession()];
    await openDialog(tester, initialShowQueue: true);

    await tester.tap(find.byKey(const ValueKey('queue-remove-playlistItem1')));
    await tester.pump();

    // Removed optimistically before server refresh finishes.
    expect(find.byKey(const ValueKey('playlistItem1')), findsNothing);

    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    expect(api.generalCommands, hasLength(1));
    expect(
      api.generalCommands.single.arguments,
      RemoteQueueProtocol.removeArgs(
        playlistItemId: 'playlistItem1',
        index: 1,
      ),
    );

    // Failure rolls back optimistic removal and displays error SnackBar.
    api.failGeneralCommands = true;
    await tester.tap(find.byKey(const ValueKey('queue-remove-playlistItem2')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('playlistItem2')), findsOneWidget);
    expect(find.textContaining('Command failed:'), findsOneWidget);

    await closeDialog(tester);
  });

  testWidgets('dragging queue handle reorders item and sends reorder command', (
    tester,
  ) async {
    api.sessions = [moonfinSession()];
    await openDialog(tester, initialShowQueue: true);

    final thirdHandle = find.byIcon(Icons.drag_handle_rounded).at(2);
    final gesture = await tester.startGesture(tester.getCenter(thirdHandle));
    await tester.pump(const Duration(milliseconds: 100));
    await gesture.moveBy(const Offset(0, -180));
    await tester.pump();
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    final reorderCalls = api.generalCommands
        .where(
          (cmd) =>
              cmd.name == RemoteQueueProtocol.commandName &&
              cmd.arguments?[RemoteQueueProtocol.actionKey] ==
                  RemoteQueueProtocol.actionReorder,
        )
        .toList();
    expect(reorderCalls, hasLength(1));
    expect(
      reorderCalls.single.arguments?[RemoteQueueProtocol.playlistItemIdKey],
      'playlistItem2',
    );
    expect(reorderCalls.single.arguments?[RemoteQueueProtocol.indexKey], '2');
    expect(
      int.parse(
        reorderCalls.single.arguments![RemoteQueueProtocol.targetIndexKey]!,
      ),
      lessThan(2),
    );

    await closeDialog(tester);
  });

  for (final withSessionService in [false, true]) {
    testWidgets(
      'syncs full queue via snapshot when server returns empty NowPlayingQueue (withSessionService: $withSessionService)',
      (tester) async {
        RemoteControlSessionService? remoteSessions;
        _CastService? cast;
        if (withSessionService) {
          cast = _CastService();
          remoteSessions = RemoteControlSessionService(
            socketHandler: socket,
            castService: cast,
            activeClient: () => GetIt.instance<MediaServerClient>(),
          );
          GetIt.instance.registerSingleton<RemoteControlSessionService>(
            remoteSessions,
          );
          addTearDown(() {
            remoteSessions?.dispose();
            cast?.activeKindNotifier.dispose();
            cast?.activeTargetNotifier.dispose();
          });
        }

        api.sessions = [
          moonfinSession(
            id: 'tv-1',
            nowPlayingItemId: 'ep-2',
            nowPlayingName: 'Second Episode',
            playlistItemId: 'playlistItem1',
            queue: const [],
          ),
          {
            'Id': 'phone-session',
            'DeviceId': 'phone',
            'DeviceName': 'Phone',
            'Client': 'Moonfin',
            'SupportsMediaControl': true,
            'SupportsRemoteControl': true,
          },
        ];

        await openDialog(tester, initialShowQueue: false);

        final syncCalls = api.generalCommands
            .where(
              (cmd) =>
                  cmd.name == RemoteQueueProtocol.commandName &&
                  cmd.arguments?[RemoteQueueProtocol.actionKey] ==
                      RemoteQueueProtocol.actionSync,
            )
            .toList();
        expect(syncCalls, hasLength(1));
        expect(syncCalls.single.sessionId, 'tv-1');
        expect(
          syncCalls.single.arguments?[RemoteQueueProtocol.replySessionIdKey],
          'phone-session',
        );

        final chunks = RemoteQueueProtocol.buildSnapshotChunks(
          sourceDeviceId: 'device-tv-1',
          revision: 1,
          currentPlaylistItemId: 'playlistItem1',
          currentIndex: 1,
          entries: const [
            RemoteQueueEntry(itemId: 'ep-1', playlistItemId: 'playlistItem0'),
            RemoteQueueEntry(itemId: 'ep-2', playlistItemId: 'playlistItem1'),
            RemoteQueueEntry(itemId: 'ep-3', playlistItemId: 'playlistItem2'),
          ],
        );
        for (final chunk in chunks) {
          socket.controller.add(
            GeneralCommandMessage(
              name: RemoteQueueProtocol.commandName,
              arguments: chunk,
            ),
          );
        }
        await tester.pumpAndSettle();

        final preview = find.byKey(const ValueKey('remote-open-queue'));
        expect(preview, findsOneWidget);
        expect(
          find.descendant(
            of: preview,
            matching: find.text('Playback queue · 2 / 3'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: preview,
            matching: find.text('Up Next: Third Episode'),
          ),
          findsOneWidget,
        );

        await tester.ensureVisible(preview);
        await tester.tap(preview);
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('playlistItem0')), findsOneWidget);
        expect(find.byKey(const ValueKey('playlistItem1')), findsOneWidget);
        expect(find.byKey(const ValueKey('playlistItem2')), findsOneWidget);
        expect(find.text('First Episode'), findsOneWidget);
        expect(find.text('Second Episode'), findsOneWidget);
        expect(find.text('Third Episode'), findsOneWidget);
        expect(find.text('Show · S1 E2'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('playlistItem1')),
            matching: find.byIcon(Icons.equalizer_rounded),
          ),
          findsOneWidget,
        );

        await closeDialog(tester);

        final unsyncCalls = api.generalCommands
            .where(
              (cmd) =>
                  cmd.name == RemoteQueueProtocol.commandName &&
                  cmd.arguments?[RemoteQueueProtocol.actionKey] ==
                      RemoteQueueProtocol.actionUnsync,
            )
            .toList();
        expect(unsyncCalls, hasLength(1));
        expect(unsyncCalls.single.sessionId, 'tv-1');
        expect(
          unsyncCalls.single.arguments?[RemoteQueueProtocol.replySessionIdKey],
          'phone-session',
        );
      },
    );
  }

  for (final withSessionService in [false, true]) {
    testWidgets(
      'probes unfiltered sessions for non-controllable self session and syncs full queue (withSessionService: $withSessionService)',
      (tester) async {
        RemoteControlSessionService? remoteSessions;
        _CastService? cast;
        if (withSessionService) {
          cast = _CastService();
          remoteSessions = RemoteControlSessionService(
            socketHandler: socket,
            castService: cast,
            activeClient: () => GetIt.instance<MediaServerClient>(),
          );
          GetIt.instance.registerSingleton<RemoteControlSessionService>(
            remoteSessions,
          );
          addTearDown(() {
            remoteSessions?.dispose();
            cast?.activeKindNotifier.dispose();
            cast?.activeTargetNotifier.dispose();
          });
        }

        api.controllableSessions = [
          moonfinSession(
            id: 'tv-1',
            nowPlayingItemId: 'ep-2',
            nowPlayingName: 'Second Episode',
            playlistItemId: 'playlistItem1',
            queue: const [],
          ),
        ];
        api.unfilteredSessions = [
          ...api.controllableSessions!,
          {
            'Id': 'phone-session',
            'DeviceId': 'phone',
            'DeviceName': 'Phone',
            'Client': 'Moonfin',
            'SupportsMediaControl': false,
            'SupportsRemoteControl': false,
            'IsActive': true,
          },
        ];

        await openDialog(tester, initialShowQueue: false);

        final syncCalls = api.generalCommands
            .where(
              (cmd) =>
                  cmd.name == RemoteQueueProtocol.commandName &&
                  cmd.arguments?[RemoteQueueProtocol.actionKey] ==
                      RemoteQueueProtocol.actionSync,
            )
            .toList();
        expect(syncCalls, hasLength(1));
        expect(syncCalls.single.sessionId, 'tv-1');
        expect(
          syncCalls.single.arguments?[RemoteQueueProtocol.replySessionIdKey],
          'phone-session',
        );
        expect(
          syncCalls.single.arguments?[RemoteQueueProtocol.targetSessionIdKey],
          'tv-1',
        );

        final chunks = RemoteQueueProtocol.buildSnapshotChunks(
          sourceDeviceId: 'device-tv-1',
          sourceSessionId: 'tv-1',
          revision: 1,
          currentPlaylistItemId: 'playlistItem1',
          currentIndex: 1,
          entries: const [
            RemoteQueueEntry(itemId: 'ep-1', playlistItemId: 'playlistItem0'),
            RemoteQueueEntry(itemId: 'ep-2', playlistItemId: 'playlistItem1'),
            RemoteQueueEntry(itemId: 'ep-3', playlistItemId: 'playlistItem2'),
          ],
        );
        for (final chunk in chunks) {
          socket.controller.add(
            GeneralCommandMessage(
              name: RemoteQueueProtocol.commandName,
              arguments: chunk,
            ),
          );
        }
        await tester.pumpAndSettle();

        final preview = find.byKey(const ValueKey('remote-open-queue'));
        expect(preview, findsOneWidget);
        expect(
          find.descendant(
            of: preview,
            matching: find.text('Playback queue · 2 / 3'),
          ),
          findsOneWidget,
        );

        await tester.ensureVisible(preview);
        await tester.tap(preview);
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('playlistItem0')), findsOneWidget);
        expect(find.byKey(const ValueKey('playlistItem1')), findsOneWidget);
        expect(find.byKey(const ValueKey('playlistItem2')), findsOneWidget);

        await closeDialog(tester);
      },
    );
  }

  testWidgets(
    'prefers SupportsRemoteControl self session over earlier active HTTP-only session',
    (tester) async {
      api.controllableSessions = [
        moonfinSession(
          id: 'tv-1',
          nowPlayingItemId: 'ep-1',
          nowPlayingName: 'First Episode',
          playlistItemId: 'playlistItem0',
          queue: const [],
        ),
      ];
      api.unfilteredSessions = [
        ...api.controllableSessions!,
        {
          'Id': 'phone-http',
          'DeviceId': 'phone',
          'DeviceName': 'Phone',
          'Client': 'Other Client',
          'SupportsMediaControl': false,
          'SupportsRemoteControl': false,
          'IsActive': true,
        },
        {
          'Id': 'phone-ws',
          'DeviceId': 'phone',
          'DeviceName': 'Phone',
          'Client': 'Moonfin',
          'SupportsMediaControl': true,
          'SupportsRemoteControl': true,
          'IsActive': false,
        },
      ];

      await openDialog(tester, initialShowQueue: false);

      final syncCalls = api.generalCommands
          .where(
            (cmd) =>
                cmd.name == RemoteQueueProtocol.commandName &&
                cmd.arguments?[RemoteQueueProtocol.actionKey] ==
                    RemoteQueueProtocol.actionSync,
          )
          .toList();
      expect(syncCalls, hasLength(1));
      expect(
        syncCalls.single.arguments?[RemoteQueueProtocol.replySessionIdKey],
        'phone-ws',
      );
      expect(
        syncCalls.single.arguments?[RemoteQueueProtocol.replySessionIdsKey],
        'phone-ws,phone-http',
      );

      await closeDialog(tester);
    },
  );

  testWidgets(
    'matches synced snapshot with case-insensitive DeviceId',
    (tester) async {
      api.sessions = [
        moonfinSession(
          id: 'tv-1',
          nowPlayingItemId: 'ep-2',
          nowPlayingName: 'Second Episode',
          playlistItemId: 'playlistItem1',
          queue: const [],
        ),
        {
          'Id': 'phone-session',
          'DeviceId': 'phone',
          'DeviceName': 'Phone',
          'Client': 'Moonfin',
          'SupportsMediaControl': true,
          'SupportsRemoteControl': true,
        },
      ];

      await openDialog(tester, initialShowQueue: true);

      final chunks = RemoteQueueProtocol.buildSnapshotChunks(
        sourceDeviceId: 'DEVICE-TV-1',
        revision: 1,
        currentPlaylistItemId: 'playlistItem1',
        currentIndex: 1,
        entries: const [
          RemoteQueueEntry(itemId: 'ep-1', playlistItemId: 'playlistItem0'),
          RemoteQueueEntry(itemId: 'ep-2', playlistItemId: 'playlistItem1'),
          RemoteQueueEntry(itemId: 'ep-3', playlistItemId: 'playlistItem2'),
        ],
      );
      for (final chunk in chunks) {
        socket.controller.add(
          GeneralCommandMessage(
            name: RemoteQueueProtocol.commandName,
            arguments: chunk,
          ),
        );
      }
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('playlistItem0')), findsOneWidget);
      expect(find.byKey(const ValueKey('playlistItem1')), findsOneWidget);
      expect(find.byKey(const ValueKey('playlistItem2')), findsOneWidget);

      await closeDialog(tester);
    },
  );

  testWidgets(
    'matches synced snapshot by SourceSessionId fallback when DeviceId differs',
    (tester) async {
      api.sessions = [
        moonfinSession(
          id: 'tv-1',
          nowPlayingItemId: 'ep-2',
          nowPlayingName: 'Second Episode',
          playlistItemId: 'playlistItem1',
          queue: const [],
        ),
        {
          'Id': 'phone-session',
          'DeviceId': 'phone',
          'DeviceName': 'Phone',
          'Client': 'Moonfin',
          'SupportsMediaControl': true,
          'SupportsRemoteControl': true,
        },
      ];

      await openDialog(tester, initialShowQueue: true);

      final chunks = RemoteQueueProtocol.buildSnapshotChunks(
        sourceDeviceId: 'different-device',
        sourceSessionId: 'tv-1',
        revision: 1,
        currentPlaylistItemId: 'playlistItem1',
        currentIndex: 1,
        entries: const [
          RemoteQueueEntry(itemId: 'ep-1', playlistItemId: 'playlistItem0'),
          RemoteQueueEntry(itemId: 'ep-2', playlistItemId: 'playlistItem1'),
          RemoteQueueEntry(itemId: 'ep-3', playlistItemId: 'playlistItem2'),
        ],
      );
      for (final chunk in chunks) {
        socket.controller.add(
          GeneralCommandMessage(
            name: RemoteQueueProtocol.commandName,
            arguments: chunk,
          ),
        );
      }
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('playlistItem0')), findsOneWidget);
      expect(find.byKey(const ValueKey('playlistItem1')), findsOneWidget);
      expect(find.byKey(const ValueKey('playlistItem2')), findsOneWidget);

      await closeDialog(tester);
    },
  );

  testWidgets(
    'tapping Queue tab forces sync request when server only returns 1-item queue and expands on snapshot',
    (tester) async {
      api.sessions = [
        moonfinSession(
          id: 'tv-1',
          nowPlayingItemId: 'ep-1',
          nowPlayingName: 'First Episode',
          playlistItemId: 'playlistItem0',
          queue: const [
            {'Id': 'ep-1', 'PlaylistItemId': 'playlistItem0'},
          ],
        ),
        {
          'Id': 'phone-session',
          'DeviceId': 'phone',
          'DeviceName': 'Phone',
          'Client': 'Moonfin',
          'SupportsMediaControl': true,
          'SupportsRemoteControl': true,
        },
      ];

      await openDialog(tester, initialShowQueue: false);

      List<({String sessionId, String name, Map<String, String>? arguments})>
      syncCalls() => api.generalCommands
          .where(
            (cmd) =>
                cmd.name == RemoteQueueProtocol.commandName &&
                cmd.arguments?[RemoteQueueProtocol.actionKey] ==
                    RemoteQueueProtocol.actionSync,
          )
          .toList();

      final initialSyncCount = syncCalls().length;
      expect(initialSyncCount, 1);

      final queueTab = find.byKey(const ValueKey('remote-tab-queue'));
      expect(queueTab, findsOneWidget);
      await tester.tap(queueTab);
      await tester.pumpAndSettle();

      expect(syncCalls().length, initialSyncCount + 1);
      expect(find.byKey(const ValueKey('playlistItem0')), findsOneWidget);
      expect(find.byKey(const ValueKey('playlistItem1')), findsNothing);

      final chunks = RemoteQueueProtocol.buildSnapshotChunks(
        sourceDeviceId: 'device-tv-1',
        sourceSessionId: 'tv-1',
        revision: 1,
        currentPlaylistItemId: 'playlistItem0',
        currentIndex: 0,
        entries: const [
          RemoteQueueEntry(itemId: 'ep-1', playlistItemId: 'playlistItem0'),
          RemoteQueueEntry(itemId: 'ep-2', playlistItemId: 'playlistItem1'),
          RemoteQueueEntry(itemId: 'ep-3', playlistItemId: 'playlistItem2'),
        ],
      );
      for (final chunk in chunks) {
        socket.controller.add(
          GeneralCommandMessage(
            name: RemoteQueueProtocol.commandName,
            arguments: chunk,
          ),
        );
      }
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('playlistItem0')), findsOneWidget);
      expect(find.byKey(const ValueKey('playlistItem1')), findsOneWidget);
      expect(find.byKey(const ValueKey('playlistItem2')), findsOneWidget);

      await closeDialog(tester);
    },
  );
}
