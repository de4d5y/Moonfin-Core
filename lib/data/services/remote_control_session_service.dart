import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:get_it/get_it.dart';
import 'package:server_core/server_core.dart';

import 'cast/cast_service.dart';
import 'cast/cast_target.dart';
import 'log_service.dart';
import 'remote_queue_protocol.dart';
import 'socket_handler.dart';

/// Tracks controllable remote sessions across the app so library long-press
/// actions, mini players, and the Remote Control sheet share the active TV
/// target and live queue state.
class RemoteControlSessionService extends ChangeNotifier {
  final SocketHandler _socketHandler;
  final CastService _castService;
  final MediaServerClient? Function() _activeClient;

  List<Map<String, dynamic>> _sessions = const [];
  String? _selectedSessionId;
  String? _selectedDeviceId;
  List<String> _selfSessionIds = const [];
  final RemoteQueueSnapshotAssembler _snapshotAssembler =
      RemoteQueueSnapshotAssembler();
  final Map<String, RemoteQueueSnapshot> _syncedQueuesByDeviceId = {};
  final Map<String, RemoteQueueSnapshot> _syncedQueuesBySessionId = {};
  DateTime? _lastFetchedAt;
  int _generation = 0;
  int _inFlightGeneration = -1;
  Future<List<Map<String, dynamic>>>? _inFlightRefresh;
  Timer? _refreshDebounce;
  StreamSubscription<ServerWebSocketMessage>? _socketEventSub;
  StreamSubscription<void>? _socketConnSub;
  bool _disposed = false;

  RemoteControlSessionService({
    required SocketHandler socketHandler,
    required CastService castService,
    required MediaServerClient? Function() activeClient,
  }) : _socketHandler = socketHandler,
       _castService = castService,
       _activeClient = activeClient {
    _socketEventSub = _socketHandler.events.listen(_handleSocketEvent);
    try {
      _socketConnSub = _socketHandler.connections.listen(
        (_) => unawaited(refreshSessions()),
      );
    } catch (_) {}
    _castService.activeKindNotifier.addListener(_onCastChanged);
    _castService.activeTargetNotifier.addListener(_onCastChanged);
    _onCastChanged();
  }

  List<Map<String, dynamic>> get sessions => List.unmodifiable(_sessions);

  String? get selectedSessionId => _selectedSessionId;

  String? get selfSessionId =>
      _selfSessionIds.isEmpty ? null : _selfSessionIds.first;

  List<String> get selfSessionIds => List.unmodifiable(_selfSessionIds);

  RemoteQueueSnapshot? syncedQueueForSession(Map<String, dynamic> session) {
    final normDeviceId = RemoteQueueProtocol.normalizeDeviceId(
      session['DeviceId']?.toString(),
    );
    if (normDeviceId.isNotEmpty) {
      final byDevice = _syncedQueuesByDeviceId[normDeviceId];
      if (byDevice != null) return byDevice;
    }
    final sessionId = session['Id']?.toString().trim();
    if (sessionId != null && sessionId.isNotEmpty) {
      return _syncedQueuesBySessionId[sessionId];
    }
    return null;
  }

  void _logSync(
    String message, {
    LogLevel level = LogLevel.info,
    Object? error,
  }) {
    if (!GetIt.instance.isRegistered<LogService>()) return;
    GetIt.instance<LogService>().log(
      LogCategory.network,
      message,
      level: level,
      error: error,
    );
  }

  Map<String, dynamic>? get selectedSession {
    final id = _selectedSessionId;
    if (id == null) return null;
    for (final session in _sessions) {
      if (session['Id']?.toString() != id) continue;
      if (_selectedDeviceId != null &&
          session['DeviceId']?.toString() != _selectedDeviceId) {
        continue;
      }
      return session;
    }
    return null;
  }

  List<Map<String, dynamic>> get playingSessions {
    final playing = [
      for (final session in _sessions)
        if (session['NowPlayingItem'] is Map) session,
    ];
    playing.sort(_comparePlayingSessions);
    return List.unmodifiable(playing);
  }

  Map<String, dynamic>? get preferredSession {
    if (_castService.activeKindNotifier.value ==
        CastTargetKind.jellyfinSession) {
      final targetId = _castService.activeTargetNotifier.value?.id;
      if (targetId != null && targetId.isNotEmpty) {
        for (final session in _sessions) {
          if (session['Id']?.toString() == targetId) {
            return session;
          }
        }
      }
    }
    final selected = selectedSession;
    if (selected != null) return selected;
    return playingSessions.firstOrNull;
  }

  String? get preferredSessionId {
    if (_castService.activeKindNotifier.value ==
        CastTargetKind.jellyfinSession) {
      final targetId = _castService.activeTargetNotifier.value?.id;
      if (targetId != null && targetId.isNotEmpty) {
        return targetId;
      }
    }
    return preferredSession?['Id']?.toString();
  }

  bool get hasActiveRemotePlayback {
    if (_castService.activeKindNotifier.value ==
            CastTargetKind.jellyfinSession &&
        (_castService.activeTargetNotifier.value?.id.isNotEmpty ?? false)) {
      return true;
    }
    return playingSessions.isNotEmpty || selectedSession != null;
  }

  void selectSession(Map<String, dynamic>? session) {
    if (_disposed) return;
    if (session == null) {
      if (_selectedSessionId == null && _selectedDeviceId == null) return;
      _selectedSessionId = null;
      _selectedDeviceId = null;
      notifyListeners();
      return;
    }
    final id = session['Id']?.toString();
    if (id == null || id.isEmpty) return;
    final deviceId = session['DeviceId']?.toString();
    if (_selectedSessionId == id && _selectedDeviceId == deviceId) return;
    _selectedSessionId = id;
    _selectedDeviceId = deviceId;
    notifyListeners();
  }

  Future<List<Map<String, dynamic>>> refreshSessions() {
    if (_disposed) return Future.value(_sessions);
    final existing = _inFlightRefresh;
    if (existing != null && _inFlightGeneration == _generation) {
      return existing;
    }
    final generation = _generation;
    _inFlightGeneration = generation;
    late final Future<List<Map<String, dynamic>>> future;
    future = _doRefreshSessions(generation).whenComplete(() {
      if (identical(_inFlightRefresh, future)) {
        _inFlightRefresh = null;
      }
    });
    _inFlightRefresh = future;
    return future;
  }

  Future<void> refreshIfStale({
    Duration maxAge = const Duration(seconds: 3),
  }) async {
    final last = _lastFetchedAt;
    if (last == null || DateTime.now().difference(last) > maxAge) {
      await refreshSessions();
    }
  }

  void clear() {
    _generation++;
    _refreshDebounce?.cancel();
    _refreshDebounce = null;
    _inFlightRefresh = null;
    _sessions = const [];
    _selectedSessionId = null;
    _selectedDeviceId = null;
    _selfSessionIds = const [];
    _syncedQueuesByDeviceId.clear();
    _syncedQueuesBySessionId.clear();
    _snapshotAssembler.clear();
    _lastFetchedAt = null;
    if (!_disposed) {
      notifyListeners();
    }
  }

  Future<void> requestQueueSync(Map<String, dynamic> session) async {
    if (_disposed || !RemoteQueueProtocol.supportsMoonfinQueueControl(session)) {
      return;
    }
    final sessionId = session['Id']?.toString();
    final replyIds = _selfSessionIds;
    if (sessionId == null || sessionId.isEmpty || replyIds.isEmpty) {
      return;
    }
    try {
      await _requireClient().sessionApi.sendGeneralCommand(
        sessionId,
        RemoteQueueProtocol.commandName,
        arguments: RemoteQueueProtocol.syncArgs(
          replySessionId: replyIds.first,
          replySessionIds: replyIds,
          targetSessionId: sessionId,
        ),
      );
    } catch (e) {
      _logSync(
        'Queue sync request failed for target=$sessionId',
        level: LogLevel.warning,
        error: e,
      );
    }
  }

  Future<void> stopQueueSync(Map<String, dynamic> session) async {
    final sessionId = session['Id']?.toString();
    final replyIds = _selfSessionIds;
    if (sessionId == null || sessionId.isEmpty || replyIds.isEmpty) {
      return;
    }
    try {
      await _requireClient().sessionApi.sendGeneralCommand(
        sessionId,
        RemoteQueueProtocol.commandName,
        arguments: RemoteQueueProtocol.unsyncArgs(
          replySessionId: replyIds.first,
          replySessionIds: replyIds,
        ),
      );
    } catch (e) {
      _logSync(
        'Queue unsync failed for target=$sessionId',
        level: LogLevel.warning,
        error: e,
      );
    }
  }

  Future<void> sendPlayNext(String sessionId, List<String> itemIds) async {
    if (sessionId.isEmpty || itemIds.isEmpty) return;
    final client = _requireClient();
    await client.sessionApi.sendPlayCommand(
      sessionId,
      playCommand: 'PlayNext',
      itemIds: itemIds,
    );
    _scheduleRefresh();
  }

  Future<void> sendPlayLast(String sessionId, List<String> itemIds) async {
    if (sessionId.isEmpty || itemIds.isEmpty) return;
    final client = _requireClient();
    await client.sessionApi.sendPlayCommand(
      sessionId,
      playCommand: 'PlayLast',
      itemIds: itemIds,
    );
    _scheduleRefresh();
  }

  Future<void> jumpToQueueItem(
    Map<String, dynamic> session, {
    required String playlistItemId,
    required int index,
    required List<String> allItemIds,
  }) async {
    final sessionId = session['Id']?.toString();
    if (sessionId == null || sessionId.isEmpty) {
      throw StateError('Remote session has no ID');
    }
    final client = _requireClient();
    if (RemoteQueueProtocol.supportsMoonfinQueueControl(session)) {
      await client.sessionApi.sendGeneralCommand(
        sessionId,
        RemoteQueueProtocol.commandName,
        arguments: RemoteQueueProtocol.jumpArgs(
          playlistItemId: playlistItemId,
          index: index,
        ),
      );
      _scheduleRefresh();
      return;
    }
    if (allItemIds.isNotEmpty && allItemIds.length <= 100) {
      await client.sessionApi.sendPlayCommand(
        sessionId,
        playCommand: 'PlayNow',
        itemIds: allItemIds,
        startIndex: index.clamp(0, allItemIds.length - 1),
      );
      _scheduleRefresh();
    }
  }

  Future<void> removeQueueItem(
    Map<String, dynamic> session, {
    required String playlistItemId,
    required int index,
  }) async {
    final sessionId = session['Id']?.toString();
    if (sessionId == null ||
        sessionId.isEmpty ||
        !RemoteQueueProtocol.supportsMoonfinQueueControl(session)) {
      throw StateError('Remote session does not support queue removal');
    }
    final client = _requireClient();
    await client.sessionApi.sendGeneralCommand(
      sessionId,
      RemoteQueueProtocol.commandName,
      arguments: RemoteQueueProtocol.removeArgs(
        playlistItemId: playlistItemId,
        index: index,
      ),
    );
    _scheduleRefresh();
  }

  Future<void> reorderQueueItem(
    Map<String, dynamic> session, {
    required String playlistItemId,
    required int fromIndex,
    required int targetIndex,
  }) async {
    final sessionId = session['Id']?.toString();
    if (sessionId == null ||
        sessionId.isEmpty ||
        !RemoteQueueProtocol.supportsMoonfinQueueControl(session)) {
      throw StateError('Remote session does not support queue reordering');
    }
    final client = _requireClient();
    await client.sessionApi.sendGeneralCommand(
      sessionId,
      RemoteQueueProtocol.commandName,
      arguments: RemoteQueueProtocol.reorderArgs(
        playlistItemId: playlistItemId,
        index: fromIndex,
        targetIndex: targetIndex,
      ),
    );
    _scheduleRefresh();
  }

  MediaServerClient _requireClient() {
    final client = _activeClient();
    if (client == null) {
      throw StateError('No active media server client');
    }
    return client;
  }

  void _onCastChanged() {
    if (_disposed) return;
    if (_castService.activeKindNotifier.value ==
        CastTargetKind.jellyfinSession) {
      final target = _castService.activeTargetNotifier.value;
      if (target != null && target.id.isNotEmpty) {
        if (_selectedSessionId != target.id) {
          _selectedSessionId = target.id;
          _selectedDeviceId = null;
          notifyListeners();
        }
        unawaited(refreshSessions());
      }
    }
  }

  void _handleSocketEvent(ServerWebSocketMessage event) {
    if (_disposed) return;
    switch (event) {
      case SessionsMessage(:final sessions):
        _applySessionsSnapshot(sessions);
      case SessionEndedMessage(:final sessionId):
        String? endedDeviceId;
        var hadSession = false;
        for (final s in _sessions) {
          if (s['Id']?.toString() == sessionId) {
            hadSession = true;
            endedDeviceId ??= s['DeviceId']?.toString();
          }
        }
        _syncedQueuesBySessionId.remove(sessionId);
        if (endedDeviceId != null) {
          final normEnded = RemoteQueueProtocol.normalizeDeviceId(
            endedDeviceId,
          );
          if (normEnded.isNotEmpty) {
            _syncedQueuesByDeviceId.remove(normEnded);
            _snapshotAssembler.removeDevice(normEnded);
          }
        }
        if (hadSession || _selectedSessionId == sessionId) {
          _sessions = List.unmodifiable([
            for (final s in _sessions)
              if (s['Id']?.toString() != sessionId) s,
          ]);
          if (_selectedSessionId == sessionId) {
            _selectedSessionId = null;
            _selectedDeviceId = null;
          }
          notifyListeners();
        }
      case PlayMessage():
      case PlaystateMessage():
        if (_sessions.isNotEmpty || _selectedSessionId != null) {
          _scheduleRefresh();
        }
      case GeneralCommandMessage(:final name, :final arguments):
        if (RemoteQueueProtocol.isQueueSnapshotCommand(name, arguments)) {
          final chunk = RemoteQueueProtocol.parseSnapshotChunk(arguments);
          if (chunk != null &&
              !RemoteQueueProtocol.sameDeviceId(
                chunk.sourceDeviceId,
                _safeDeviceId(_activeClient()),
              )) {
            final snapshot = _snapshotAssembler.addChunk(chunk);
            if (snapshot != null) {
              final normDeviceId = RemoteQueueProtocol.normalizeDeviceId(
                snapshot.sourceDeviceId,
              );
              final sourceSessionId = snapshot.sourceSessionId;
              if (snapshot.entries.isEmpty) {
                if (normDeviceId.isNotEmpty) {
                  _syncedQueuesByDeviceId.remove(normDeviceId);
                }
                if (sourceSessionId != null && sourceSessionId.isNotEmpty) {
                  _syncedQueuesBySessionId.remove(sourceSessionId);
                }
              } else {
                if (normDeviceId.isNotEmpty) {
                  _syncedQueuesByDeviceId[normDeviceId] = snapshot;
                }
                if (sourceSessionId != null && sourceSessionId.isNotEmpty) {
                  _syncedQueuesBySessionId[sourceSessionId] = snapshot;
                }
              }
              _logSync(
                'Queue snapshot received: device=${snapshot.sourceDeviceId} '
                'rev=${snapshot.revision} entries=${snapshot.entries.length}',
              );
              notifyListeners();
            }
          }
          return;
        }
        if (_sessions.isNotEmpty || _selectedSessionId != null) {
          _scheduleRefresh();
        }
      default:
        break;
    }
  }

  void _scheduleRefresh() {
    if (_disposed) return;
    _refreshDebounce?.cancel();
    _refreshDebounce = Timer(const Duration(milliseconds: 350), () {
      _refreshDebounce = null;
      if (!_disposed) {
        unawaited(refreshSessions());
      }
    });
  }

  Future<List<Map<String, dynamic>>> _doRefreshSessions(int generation) async {
    final client = _activeClient();
    if (client == null ||
        client.accessToken == null ||
        client.accessToken!.isEmpty) {
      return _sessions;
    }

    List<Map<String, dynamic>> strictSessions = const [];
    try {
      strictSessions = await client.sessionApi.getSessions(
        controllableByUserId: client.userId,
      );
    } catch (_) {}

    if (_disposed ||
        generation != _generation ||
        !identical(client, _activeClient())) {
      return _sessions;
    }

    final selfDeviceId = _safeDeviceId(client);
    final selfClientName = _safeClientName(client);
    final strictSelf = RemoteQueueProtocol.selectSelfSessionIds(
      strictSessions,
      selfDeviceId: selfDeviceId,
      selfClientName: selfClientName,
    );

    List<Map<String, dynamic>> fallbackSessions = const [];
    List<Map<String, dynamic>> selfProbeSessions = const [];
    if (strictSessions.isEmpty) {
      try {
        fallbackSessions = await client.sessionApi.getSessions();
      } catch (_) {}
    } else if (!strictSelf.hasControllableMatch &&
        strictSessions.any(
          (s) =>
              RemoteQueueProtocol.supportsMoonfinQueueControl(s) &&
              s['NowPlayingItem'] is Map,
        )) {
      try {
        selfProbeSessions = await client.sessionApi.getSessions();
      } catch (_) {}
    }

    if (_disposed ||
        generation != _generation ||
        !identical(client, _activeClient())) {
      return _sessions;
    }

    final merged = strictSessions.isEmpty
        ? _mergeUniqueSessions(fallbackSessions)
        : _mergeUniqueSessions(strictSessions);
    _applySessionsSnapshot(
      merged,
      selfDeviceId: selfDeviceId,
      selfClientName: selfClientName,
      extraSelfSessions: selfProbeSessions,
    );
    return _sessions;
  }

  String? _safeDeviceId(MediaServerClient? client) {
    if (client == null) return null;
    try {
      return client.deviceInfo.id;
    } catch (_) {
      return null;
    }
  }

  String? _safeClientName(MediaServerClient? client) {
    if (client == null) return null;
    try {
      return client.deviceInfo.appName;
    } catch (_) {
      return null;
    }
  }

  void _applySessionsSnapshot(
    List<Map<String, dynamic>> rawSessions, {
    String? selfDeviceId,
    String? selfClientName,
    List<Map<String, dynamic>> extraSelfSessions = const [],
  }) {
    if (_disposed) return;
    _lastFetchedAt = DateTime.now();
    final activeClient = _activeClient();
    final selfId = selfDeviceId ?? _safeDeviceId(activeClient);
    final clientName = selfClientName ?? _safeClientName(activeClient);
    final merged = _mergeUniqueSessions(rawSessions);
    final selfMatch = RemoteQueueProtocol.selectSelfSessionIds(
      extraSelfSessions.isEmpty
          ? merged
          : _mergeUniqueSessions([...merged, ...extraSelfSessions]),
      selfDeviceId: selfId,
      selfClientName: clientName,
    );
    if (selfMatch.allIds.isNotEmpty) {
      _selfSessionIds = selfMatch.allIds;
    }

    final filtered = <Map<String, dynamic>>[];
    for (final session in merged) {
      final deviceId = session['DeviceId']?.toString();
      if (RemoteQueueProtocol.sameDeviceId(deviceId, selfId)) {
        continue;
      }
      if (_isPotentiallyControllable(session)) {
        filtered.add(session);
      }
    }

    final now = DateTime.now();
    final activePlayingDevices = <String>{
      for (final session in filtered)
        if (session['NowPlayingItem'] is Map)
          if (RemoteQueueProtocol.normalizeDeviceId(
            session['DeviceId']?.toString(),
          ) case final normId when normId.isNotEmpty)
            normId,
    };
    final activePlayingSessionIds = <String>{
      for (final session in filtered)
        if (session['NowPlayingItem'] is Map && session['Id'] != null)
          session['Id'].toString(),
    };
    _syncedQueuesByDeviceId.removeWhere((normDeviceId, snapshot) {
      final keep =
          activePlayingDevices.contains(normDeviceId) ||
          now.difference(snapshot.receivedAt) < const Duration(seconds: 5);
      if (!keep) {
        _snapshotAssembler.removeDevice(normDeviceId);
      }
      return !keep;
    });
    _syncedQueuesBySessionId.removeWhere((sessionId, snapshot) {
      return !activePlayingSessionIds.contains(sessionId) &&
          now.difference(snapshot.receivedAt) >= const Duration(seconds: 5);
    });

    if (_selectedSessionId != null) {
      Map<String, dynamic>? match;
      for (final session in filtered) {
        if (session['Id']?.toString() != _selectedSessionId) continue;
        if (_selectedDeviceId != null &&
            !RemoteQueueProtocol.sameDeviceId(
              session['DeviceId']?.toString(),
              _selectedDeviceId,
            ) &&
            session['DeviceId']?.toString() != _selectedDeviceId) {
          continue;
        }
        match = session;
        break;
      }
      if (match == null) {
        _selectedSessionId = null;
        _selectedDeviceId = null;
      } else {
        _selectedDeviceId ??= match['DeviceId']?.toString();
      }
    }

    _sessions = List.unmodifiable(filtered);
    notifyListeners();
  }

  int _comparePlayingSessions(
    Map<String, dynamic> a,
    Map<String, dynamic> b,
  ) {
    final aId = a['Id']?.toString();
    final bId = b['Id']?.toString();
    if (_selectedSessionId != null) {
      if (aId == _selectedSessionId && bId != _selectedSessionId) return -1;
      if (bId == _selectedSessionId && aId != _selectedSessionId) return 1;
    }

    final aPaused = (a['PlayState'] as Map?)?['IsPaused'] as bool? ?? false;
    final bPaused = (b['PlayState'] as Map?)?['IsPaused'] as bool? ?? false;
    if (aPaused != bPaused) return aPaused ? 1 : -1;

    final aLast = DateTime.tryParse(a['LastActivityDate']?.toString() ?? '');
    final bLast = DateTime.tryParse(b['LastActivityDate']?.toString() ?? '');
    if (aLast != null && bLast != null) return bLast.compareTo(aLast);
    if (aLast != null) return -1;
    if (bLast != null) return 1;
    return 0;
  }

  static List<Map<String, dynamic>> _mergeUniqueSessions(
    List<Map<String, dynamic>> sessions,
  ) {
    final byId = <String, Map<String, dynamic>>{};
    for (final session in sessions) {
      final id = session['Id']?.toString();
      if (id == null || id.isEmpty) continue;
      byId.putIfAbsent(id, () => session);
    }
    return byId.values.toList();
  }

  static bool _isPotentiallyControllable(Map<String, dynamic> session) {
    final supportsRemote = session['SupportsRemoteControl'];
    if (supportsRemote is bool && supportsRemote) return true;

    final supportsMedia = session['SupportsMediaControl'];
    if (supportsMedia is bool && supportsMedia) return true;

    final capabilities = session['Capabilities'];
    final commands =
        session['SupportedCommands'] ??
        (capabilities is Map ? capabilities['SupportedCommands'] : null);
    if (commands is List) {
      return commands.whereType<String>().isNotEmpty;
    }
    return false;
  }

  @override
  void dispose() {
    _disposed = true;
    _refreshDebounce?.cancel();
    _refreshDebounce = null;
    _socketEventSub?.cancel();
    _socketEventSub = null;
    _socketConnSub?.cancel();
    _socketConnSub = null;
    _castService.activeKindNotifier.removeListener(_onCastChanged);
    _castService.activeTargetNotifier.removeListener(_onCastChanged);
    super.dispose();
  }
}
