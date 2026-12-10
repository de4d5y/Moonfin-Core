import 'dart:async';

import 'package:flutter/material.dart';
import 'package:get_it/get_it.dart';
import 'package:moonfin_design/moonfin_design.dart';
import 'package:server_core/server_core.dart';

import '../../data/services/log_service.dart';
import '../../data/services/remote_command_queue.dart';
import '../../data/services/remote_control_session_service.dart';
import '../../data/services/remote_queue_protocol.dart';
import '../../data/services/remote_volume_sender.dart';
import '../../data/services/socket_handler.dart';
import '../../l10n/app_localizations.dart';
import '../util/error_message.dart';
import 'bounded_network_image.dart';
import 'overlay_sheet.dart';
import 'remote_navigation_pad.dart';
import 'remote_search_sheet.dart';

// The media notification can ask for the sheet while it is already open, or
// before the route has built it.
bool _remoteControlOpening = false;
State? _openRemoteControlSheet;

void showRemoteControlDialog(
  BuildContext context, {
  String? initialSessionId,
  bool initialShowQueue = false,
}) {
  if (_remoteControlOpening || (_openRemoteControlSheet?.mounted ?? false)) {
    return;
  }
  _remoteControlOpening = true;
  showFocusRestoringModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _RemoteControlSheet(
      initialSessionId: initialSessionId,
      initialShowQueue: initialShowQueue,
    ),
  ).whenComplete(() => _remoteControlOpening = false);
}

class _RemoteControlSheet extends StatefulWidget {
  const _RemoteControlSheet({
    this.initialSessionId,
    this.initialShowQueue = false,
  });

  final String? initialSessionId;
  final bool initialShowQueue;

  @override
  State<_RemoteControlSheet> createState() => _RemoteControlSheetState();
}

class _RemoteControlSheetState extends State<_RemoteControlSheet>
    with WidgetsBindingObserver {
  late final SessionApi _sessionApi;
  late final String? _userId;
  RemoteCommandQueue? _navigation;
  bool _suspended = false;
  List<Map<String, dynamic>> _sessions = [];
  bool _loading = true;
  bool _fetching = false;
  String? _error;
  Map<String, dynamic>? _selectedSession;
  bool _busy = false;
  double? _seekPosition;
  double? _volume;
  String? _volumeSessionId;
  RemoteVolumeSender? _volumeSender;
  int _volumeRequest = 0;
  bool _volumeDragging = false;
  Timer? _volumeRefreshTimer;
  Timer? _volumeConfirmationTimer;
  Timer? _refreshTimer;
  StreamSubscription<ServerWebSocketMessage>? _socketSub;
  final _searchConnected = ValueNotifier<bool>(true);
  String? _searchSessionId;
  String? _searchDeviceId;
  bool _openingSearch = false;
  bool _appliedInitialSelection = false;
  late bool _showQueue;
  bool _pendingScrollToCurrent = false;
  RemoteControlSessionService? _remoteSessions;
  String? _selfSessionId;
  List<String> _selfSessionIds = const [];
  String? _syncedSessionId;
  List<String> _syncedReplySessionIds = const [];
  DateTime? _lastSyncRequestAt;
  Timer? _selfSessionRetryTimer;
  bool _refreshQueued = false;
  StreamSubscription<void>? _socketConnSub;
  final RemoteQueueSnapshotAssembler _localSnapshotAssembler =
      RemoteQueueSnapshotAssembler();
  final Map<String, RemoteQueueSnapshot> _localSyncedQueues = {};
  final Map<String, RemoteQueueSnapshot> _localSyncedQueuesBySessionId = {};
  bool _expandedFromSync = false;
  final Map<String, Map<String, dynamic>> _itemMetadata = {};
  final Set<String> _fetchingItemIds = {};
  final Set<String> _failedItemIds = {};
  List<RemoteQueueEntry>? _optimisticQueue;
  String? _optimisticQueueSessionId;
  int _queueMutationSeq = 0;
  int _pendingQueueMutations = 0;
  Future<void> _queueMutationChain = Future.value();

  @override
  void initState() {
    super.initState();
    _remoteControlOpening = false;
    _openRemoteControlSheet = this;
    _showQueue = widget.initialShowQueue;
    _pendingScrollToCurrent = widget.initialShowQueue;
    _sessionApi = GetIt.instance<MediaServerClient>().sessionApi;
    _userId = GetIt.instance<MediaServerClient>().userId;
    _remoteSessions = GetIt.instance.isRegistered<RemoteControlSessionService>()
        ? GetIt.instance<RemoteControlSessionService>()
        : null;
    _remoteSessions?.addListener(_onRemoteSessionsChanged);
    WidgetsBinding.instance.addObserver(this);
    _load();
    _refreshTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => _refresh(),
    );
    try {
      GetIt.instance<SocketHandler>().retryNow();
    } catch (_) {}
    try {
      _socketConnSub = GetIt.instance<SocketHandler>().connections.listen((_) {
        _syncedSessionId = null;
        _syncedReplySessionIds = const [];
        _lastSyncRequestAt = null;
        unawaited(_refresh());
      });
    } catch (_) {}
    _socketSub = GetIt.instance<SocketHandler>().events.listen((event) {
      switch (event) {
        case SessionEndedMessage(:final sessionId):
          final selected = _selectedSession;
          final endedDeviceId = selected != null && selected['Id'] == sessionId
              ? selected['DeviceId']?.toString()
              : null;
          _localSyncedQueuesBySessionId.remove(sessionId);
          if (endedDeviceId != null) {
            final normEnded = RemoteQueueProtocol.normalizeDeviceId(
              endedDeviceId,
            );
            if (normEnded.isNotEmpty) {
              _localSyncedQueues.remove(normEnded);
              _localSnapshotAssembler.removeDevice(normEnded);
            }
          }
          if (_syncedSessionId == sessionId) {
            _syncedSessionId = null;
            _lastSyncRequestAt = null;
          }
          if (_searchSessionId == sessionId) _searchConnected.value = false;
          if (_selectedSession?['Id'] == sessionId) {
            _cancelNavigation();
            _cancelVolume();
            setState(() {
              _selectedSession = null;
              _optimisticQueue = null;
              _optimisticQueueSessionId = null;
              _showQueue = false;
            });
          }
          _refresh();
        case SessionsMessage():
        case PlayMessage():
        case PlaystateMessage():
          _refresh();
        case GeneralCommandMessage(:final name, :final arguments):
          if (RemoteQueueProtocol.isQueueSnapshotCommand(name, arguments)) {
            if (_remoteSessions == null) {
              _handleLocalSnapshotCommand(arguments);
            }
            break;
          }
          _refresh();
        default:
          break;
      }
    });
  }

  @override
  void dispose() {
    _selfSessionRetryTimer?.cancel();
    _selfSessionRetryTimer = null;
    _stopQueueSync();
    _remoteSessions?.removeListener(_onRemoteSessionsChanged);
    _socketConnSub?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _cancelNavigation();
    _cancelVolume();
    _socketSub?.cancel();
    _refreshTimer?.cancel();
    _searchConnected.dispose();
    super.dispose();
  }

  void _cancelNavigation() {
    _navigation?.close();
    _navigation = null;
  }

  void _cancelVolume() {
    _volumeRefreshTimer?.cancel();
    _volumeRefreshTimer = null;
    _volumeConfirmationTimer?.cancel();
    _volumeConfirmationTimer = null;
    _volumeSender?.close();
    _volumeSender = null;
    _volumeRequest++;
    _volume = null;
    _volumeSessionId = null;
    _volumeDragging = false;
  }

  Future<void> _sendVolume(String command, {int? volume}) async {
    final session = _selectedSession;
    final id = session?['Id']?.toString();
    if (_suspended ||
        !_sameAccount ||
        session == null ||
        id == null ||
        !_supportsCommand(session, command)) {
      return;
    }
    final sender = _volumeSender ??= RemoteVolumeSender((name, level) async {
      final current = _selectedSession;
      if (_suspended ||
          !_sameAccount ||
          current == null ||
          current['Id']?.toString() != id ||
          current['DeviceId'] != session['DeviceId'] ||
          !_supportsCommand(current, name)) {
        throw StateError('Remote volume target is unavailable');
      }
      await _sessionApi.sendGeneralCommand(
        id,
        name,
        arguments: level == null ? null : {'Volume': '$level'},
      );
    });
    final request = ++_volumeRequest;
    _volumeRefreshTimer?.cancel();
    _volumeConfirmationTimer?.cancel();
    setState(() {
      _volume = volume?.toDouble();
      _volumeSessionId = id;
      _volumeDragging = false;
    });
    try {
      await sender.add(command, volume: volume);
      if (!mounted || request != _volumeRequest) return;
      if (volume != null) {
        // Older receivers only report every five seconds, so this bounds the
        // optimistic display without delaying or retrying the command. A
        // session that reports no level keeps ours, as it's the only number
        // either side knows.
        _volumeConfirmationTimer = Timer(const Duration(seconds: 6), () {
          if (!mounted || request != _volumeRequest) return;
          if (_selectedSession?['PlayState']?['VolumeLevel'] is num) {
            setState(_cancelVolume);
          } else {
            _volumeRefreshTimer?.cancel();
            _volumeRequest++;
          }
        });
      }
      _scheduleVolumeRefresh(request);
    } catch (error) {
      if (!mounted || request != _volumeRequest) return;
      setState(_cancelVolume);
      final l10n = AppLocalizations.of(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.remoteCommandFailed(describeError(error, l10n))),
        ),
      );
    }
  }

  void _scheduleVolumeRefresh(
    int request, {
    Duration delay = const Duration(milliseconds: 300),
  }) {
    _volumeRefreshTimer = Timer(delay, () async {
      if (!mounted || request != _volumeRequest) return;
      await _refresh();
      if (mounted && request == _volumeRequest && _volume != null) {
        _scheduleVolumeRefresh(request, delay: const Duration(seconds: 1));
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _suspended = true;
      _cancelNavigation();
      _cancelVolume();
    } else if (state == AppLifecycleState.resumed) {
      _suspended = false;
      try {
        GetIt.instance<SocketHandler>().retryNow();
      } catch (_) {}
      unawaited(_refresh());
    }
  }

  bool get _sameAccount {
    if (!GetIt.instance.isRegistered<MediaServerClient>()) return false;
    final client = GetIt.instance<MediaServerClient>();
    return identical(client.sessionApi, _sessionApi) &&
        client.userId == _userId;
  }

  void _sendNavigation(String command) {
    final session = _selectedSession;
    final id = session?['Id']?.toString();
    if (_openingSearch ||
        _suspended ||
        !_sameAccount ||
        session == null ||
        id == null ||
        !_supportsCommand(session, command)) {
      _cancelNavigation();
      return;
    }
    if (_navigation == null) {
      late final RemoteCommandQueue queue;
      queue = RemoteCommandQueue(
        send: (name) async {
          final current = _selectedSession;
          if (!_sameAccount ||
              current == null ||
              current['Id']?.toString() != id ||
              current['DeviceId'] != session['DeviceId'] ||
              !_supportsCommand(current, name)) {
            _cancelNavigation();
            return;
          }
          await _sessionApi.sendGeneralCommand(id, name);
        },
        onError: (error) {
          if (!mounted || !identical(_navigation, queue)) return;
          // Overflow can fail while a request is still in flight. Keep the
          // closed queue until it settles so a later tap can't overtake it.
          unawaited(
            queue.settled.then((_) {
              if (identical(_navigation, queue)) _navigation = null;
            }),
          );
          final l10n = AppLocalizations.of(context);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                l10n.remoteCommandFailed(describeError(error, l10n)),
              ),
            ),
          );
        },
      );
      _navigation = queue;
    }
    _navigation!.add(command);
  }

  Future<void> _load() async {
    if (_fetching) return;
    _fetching = true;
    final volumeRequest = _volumeRequest;
    final loadStartSeq = _queueMutationSeq;
    try {
      final client = GetIt.instance<MediaServerClient>();
      if (!_sameAccount) {
        _selfSessionRetryTimer?.cancel();
        _selfSessionRetryTimer = null;
        _stopQueueSync();
        _cancelNavigation();
        _cancelVolume();
        _searchConnected.value = false;
        _localSyncedQueues.clear();
        _localSyncedQueuesBySessionId.clear();
        _localSnapshotAssembler.clear();
        _selfSessionId = null;
        _selfSessionIds = const [];
        _itemMetadata.clear();
        _fetchingItemIds.clear();
        _failedItemIds.clear();
        if (mounted) {
          setState(() {
            _sessions = [];
            _selectedSession = null;
            _optimisticQueue = null;
            _optimisticQueueSessionId = null;
            _showQueue = false;
            _loading = false;
          });
        }
        return;
      }
      String? selfDeviceId;
      try {
        selfDeviceId = client.deviceInfo.id;
      } catch (_) {}
      String? selfClientName;
      try {
        selfClientName = client.deviceInfo.appName;
      } catch (_) {}

      List<Map<String, dynamic>> strictSessions = const [];
      try {
        strictSessions = await _sessionApi.getSessions(
          controllableByUserId: client.userId,
        );
      } catch (_) {}

      final strictSelf = RemoteQueueProtocol.selectSelfSessionIds(
        strictSessions,
        selfDeviceId: selfDeviceId,
        selfClientName: selfClientName,
      );

      List<Map<String, dynamic>> fallbackSessions = const [];
      List<Map<String, dynamic>> selfProbeSessions = const [];
      if (strictSessions.isEmpty) {
        try {
          fallbackSessions = await _sessionApi.getSessions();
        } catch (_) {}
      } else if (!strictSelf.hasControllableMatch &&
          strictSessions.any(
            (s) =>
                RemoteQueueProtocol.supportsMoonfinQueueControl(s) &&
                s['NowPlayingItem'] is Map,
          )) {
        try {
          selfProbeSessions = await _sessionApi.getSessions();
        } catch (_) {}
      }

      final sessions = strictSessions.isEmpty
          ? _mergeUniqueSessions(fallbackSessions)
          : _mergeUniqueSessions(strictSessions);
      if (!mounted) return;
      if (!_sameAccount) {
        _selfSessionRetryTimer?.cancel();
        _selfSessionRetryTimer = null;
        _stopQueueSync();
        _cancelNavigation();
        _cancelVolume();
        _searchConnected.value = false;
        _localSyncedQueues.clear();
        _localSyncedQueuesBySessionId.clear();
        _localSnapshotAssembler.clear();
        _selfSessionId = null;
        _selfSessionIds = const [];
        _itemMetadata.clear();
        _fetchingItemIds.clear();
        _failedItemIds.clear();
        setState(() {
          _sessions = [];
          _selectedSession = null;
          _optimisticQueue = null;
          _optimisticQueueSessionId = null;
          _showQueue = false;
          _loading = false;
        });
        return;
      }
      final selfMatch = RemoteQueueProtocol.selectSelfSessionIds(
        selfProbeSessions.isEmpty
            ? sessions
            : _mergeUniqueSessions([...sessions, ...selfProbeSessions]),
        selfDeviceId: selfDeviceId,
        selfClientName: selfClientName,
      );
      if (selfMatch.allIds.isNotEmpty) {
        _selfSessionIds = selfMatch.allIds;
        _selfSessionId = selfMatch.primaryId;
      }
      final controllable = <Map<String, dynamic>>[];
      for (final s in sessions) {
        final deviceId = s['DeviceId']?.toString();
        if (RemoteQueueProtocol.sameDeviceId(deviceId, selfDeviceId)) {
          continue;
        }
        if (_isPotentiallyControllable(s)) {
          controllable.add(s);
        }
      }
      final now = DateTime.now();
      final activePlayingDevices = <String>{
        for (final s in controllable)
          if (s['NowPlayingItem'] is Map)
            if (RemoteQueueProtocol.normalizeDeviceId(
              s['DeviceId']?.toString(),
            ) case final normId when normId.isNotEmpty)
              normId,
      };
      final activePlayingSessionIds = <String>{
        for (final s in controllable)
          if (s['NowPlayingItem'] is Map && s['Id'] != null)
            s['Id'].toString(),
      };
      _localSyncedQueues.removeWhere((normDeviceId, snapshot) {
        final keep =
            activePlayingDevices.contains(normDeviceId) ||
            now.difference(snapshot.receivedAt) < const Duration(seconds: 5);
        if (!keep) {
          _localSnapshotAssembler.removeDevice(normDeviceId);
        }
        return !keep;
      });
      _localSyncedQueuesBySessionId.removeWhere((sessionId, snapshot) {
        return !activePlayingSessionIds.contains(sessionId) &&
            now.difference(snapshot.receivedAt) >= const Duration(seconds: 5);
      });
      if (_searchSessionId != null) {
        _searchConnected.value =
            identical(client.sessionApi, _sessionApi) &&
            controllable.any(
              (s) =>
                  s['Id']?.toString() == _searchSessionId &&
                  s['DeviceId']?.toString() == _searchDeviceId,
            );
      }
      _seedMetadataFromSessions(controllable);
      setState(() {
        _sessions = controllable;
        _loading = false;
        _error = null;
        if (_selectedSession != null) {
          final id = _selectedSession!['Id'];
          final deviceId = _selectedSession!['DeviceId'];
          _selectedSession = controllable
              .cast<Map<String, dynamic>?>()
              .firstWhere(
                (s) =>
                    s?['Id'] == id &&
                    (s?['DeviceId'] == deviceId ||
                        RemoteQueueProtocol.sameDeviceId(
                          s?['DeviceId']?.toString(),
                          deviceId?.toString(),
                        )),
                orElse: () => null,
              );
          if (_selectedSession == null) {
            _cancelNavigation();
            _cancelVolume();
            _optimisticQueue = null;
            _optimisticQueueSessionId = null;
            _showQueue = false;
          }
        }
        if (!_appliedInitialSelection) {
          final targetId =
              widget.initialSessionId ?? _remoteSessions?.selectedSessionId;
          if (targetId != null) {
            final initialSession = controllable
                .where((s) => s['Id']?.toString() == targetId)
                .firstOrNull;
            if (initialSession != null) {
              _appliedInitialSelection = true;
              _selectedSession ??= initialSession;
            }
          }
        }
        final selected = _selectedSession;
        if (selected != null) {
          final selectedId = selected['Id']?.toString();
          if (selectedId != _optimisticQueueSessionId ||
              (loadStartSeq == _queueMutationSeq &&
                  _pendingQueueMutations == 0)) {
            _optimisticQueue = null;
            _optimisticQueueSessionId = null;
          }
          if (selected['NowPlayingItem'] == null &&
              _effectiveQueueFor(selected).isEmpty) {
            _showQueue = false;
          }
        }
        _reconcileVolume(volumeRequest);
      });
      if (_selectedSession != null) {
        _maybeRequestQueueSync(_selectedSession!);
        final needsSelfRetry =
            _effectiveReplySessionIds().isEmpty &&
            RemoteQueueProtocol.supportsMoonfinQueueControl(
              _selectedSession!,
            ) &&
            _selectedSession!['NowPlayingItem'] is Map;
        if (needsSelfRetry) {
          _selfSessionRetryTimer ??= Timer(
            const Duration(milliseconds: 1500),
            () {
              _selfSessionRetryTimer = null;
              if (mounted) unawaited(_refresh());
            },
          );
        } else {
          _selfSessionRetryTimer?.cancel();
          _selfSessionRetryTimer = null;
        }
        unawaited(_hydrateQueueMetadata(_selectedSession!));
      } else {
        _selfSessionRetryTimer?.cancel();
        _selfSessionRetryTimer = null;
        _stopQueueSync();
      }
    } catch (e) {
      if (!mounted) return;
      _cancelNavigation();
      _cancelVolume();
      if (_searchSessionId != null) _searchConnected.value = false;
      setState(() {
        _error = describeError(e, AppLocalizations.of(context));
        _loading = false;
      });
    } finally {
      _fetching = false;
      if (_refreshQueued && mounted) {
        _refreshQueued = false;
        unawaited(_load());
      }
    }
  }

  List<Map<String, dynamic>> _mergeUniqueSessions(
    List<Map<String, dynamic>> sessions,
  ) {
    final byId = <String, Map<String, dynamic>>{};
    for (final session in sessions) {
      final id = session['Id']?.toString();
      if (id == null || id.isEmpty) {
        continue;
      }

      byId.putIfAbsent(id, () => session);
    }

    return byId.values.toList();
  }

  bool _isPotentiallyControllable(Map<String, dynamic> session) {
    final supportsRemote = session['SupportsRemoteControl'];
    if (supportsRemote is bool && supportsRemote) {
      return true;
    }

    final supportsMedia = session['SupportsMediaControl'];
    if (supportsMedia is bool && supportsMedia) {
      return true;
    }

    final capabilities = session['Capabilities'];
    final commands =
        session['SupportedCommands'] ??
        (capabilities is Map ? capabilities['SupportedCommands'] : null);
    if (commands is List) {
      return commands.whereType<String>().isNotEmpty;
    }

    return false;
  }

  Future<void> _refresh() async {
    if (_fetching) {
      _refreshQueued = true;
      return;
    }
    await _load();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
      await Future.delayed(const Duration(milliseconds: 300));
      await _refresh();
    } catch (e) {
      if (mounted) {
        final l10n = AppLocalizations.of(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l10n.remoteCommandFailed(describeError(e, l10n))),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _sendPlayState(String command, {int? seekTicks}) {
    final id = _selectedSession?['Id']?.toString();
    if (id == null) return Future.value();
    return _run(
      () => _sessionApi.sendPlayStateCommand(
        id,
        command,
        seekPositionTicks: seekTicks,
      ),
    );
  }

  Future<void> _openSearch() async {
    final session = _selectedSession;
    final id = session?['Id']?.toString();
    if (_openingSearch || session == null || id == null) return;
    _openingSearch = true;
    try {
      final navigation = _navigation;
      _cancelNavigation();
      await navigation?.settled;
      if (!mounted ||
          _suspended ||
          !_sameAccount ||
          _selectedSession?['Id']?.toString() != id ||
          _selectedSession?['DeviceId'] != session['DeviceId']) {
        return;
      }
      _searchSessionId = id;
      _searchDeviceId = session['DeviceId']?.toString();
      _searchConnected.value = true;
      await showFocusRestoringModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        builder: (_) => RemoteSearchSheet(
          sessionApi: _sessionApi,
          sessionId: id,
          deviceName:
              session['DeviceName']?.toString() ??
              session['Client']?.toString() ??
              '',
          // Moonfin's receivers replace the phrase. Others may insert text,
          // so leave their SendString as an explicit one-shot send.
          liveUpdates: (session['Client']?.toString() ?? '')
              .toLowerCase()
              .contains('moonfin'),
          connected: _searchConnected,
        ),
      );
    } finally {
      _openingSearch = false;
      _searchSessionId = null;
      _searchDeviceId = null;
    }
  }

  /// A successful command POST doesn't mean Sessions has its new volume yet.
  void _reconcileVolume(int request) {
    final held = _volume;
    if (held == null) return;

    final currentId = _selectedSession?['Id']?.toString();
    if (currentId == null || currentId != _volumeSessionId) {
      _cancelVolume();
      return;
    }
    final reported = _selectedSession?['PlayState']?['VolumeLevel'];
    if (request == _volumeRequest &&
        !_volumeDragging &&
        !(_volumeSender?.isSending ?? false) &&
        reported is num &&
        reported.round() == held.round()) {
      _cancelVolume();
    }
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

  RemoteQueueSnapshot? _syncedQueueFor(Map<String, dynamic> session) {
    if (_remoteSessions != null) {
      return _remoteSessions!.syncedQueueForSession(session);
    }
    final normDeviceId = RemoteQueueProtocol.normalizeDeviceId(
      session['DeviceId']?.toString(),
    );
    if (normDeviceId.isNotEmpty) {
      final byDevice = _localSyncedQueues[normDeviceId];
      if (byDevice != null) return byDevice;
    }
    final sessionId = session['Id']?.toString().trim();
    if (sessionId != null && sessionId.isNotEmpty) {
      return _localSyncedQueuesBySessionId[sessionId];
    }
    return null;
  }

  void _syncSelectionUiForSnapshot(Map<String, dynamic> selected) {
    final selectedId = selected['Id']?.toString();
    final synced = _syncedQueueFor(selected);
    if (synced != null &&
        _pendingQueueMutations == 0 &&
        selectedId != null &&
        _optimisticQueueSessionId == selectedId) {
      _optimisticQueue = null;
      _optimisticQueueSessionId = null;
    }
    if (_showQueue &&
        !_expandedFromSync &&
        RemoteQueueProtocol.resolveQueue(selected, syncedSnapshot: synced)
                .length >
            1) {
      _pendingScrollToCurrent = true;
      _expandedFromSync = true;
    }
    unawaited(_hydrateQueueMetadata(selected));
  }

  void _onRemoteSessionsChanged() {
    if (!mounted) return;
    final selected = _selectedSession;
    if (selected != null) {
      _syncSelectionUiForSnapshot(selected);
    }
    setState(() {});
  }

  void _handleLocalSnapshotCommand(Map<String, String> arguments) {
    final chunk = RemoteQueueProtocol.parseSnapshotChunk(arguments);
    if (chunk == null) return;
    String? selfDeviceId;
    try {
      if (GetIt.instance.isRegistered<MediaServerClient>()) {
        selfDeviceId = GetIt.instance<MediaServerClient>().deviceInfo.id;
      }
    } catch (_) {}
    if (RemoteQueueProtocol.sameDeviceId(chunk.sourceDeviceId, selfDeviceId)) {
      return;
    }
    final snapshot = _localSnapshotAssembler.addChunk(chunk);
    if (snapshot == null || !mounted) return;
    final normDeviceId = RemoteQueueProtocol.normalizeDeviceId(
      snapshot.sourceDeviceId,
    );
    final sourceSessionId = snapshot.sourceSessionId;
    if (snapshot.entries.isEmpty) {
      if (normDeviceId.isNotEmpty) {
        _localSyncedQueues.remove(normDeviceId);
      }
      if (sourceSessionId != null && sourceSessionId.isNotEmpty) {
        _localSyncedQueuesBySessionId.remove(sourceSessionId);
      }
    } else {
      if (normDeviceId.isNotEmpty) {
        _localSyncedQueues[normDeviceId] = snapshot;
      }
      if (sourceSessionId != null && sourceSessionId.isNotEmpty) {
        _localSyncedQueuesBySessionId[sourceSessionId] = snapshot;
      }
    }
    _logSync(
      'Local queue snapshot received: device=${snapshot.sourceDeviceId} '
      'rev=${snapshot.revision} entries=${snapshot.entries.length}',
    );
    final selected = _selectedSession;
    if (selected != null &&
        (RemoteQueueProtocol.sameDeviceId(
              selected['DeviceId']?.toString(),
              snapshot.sourceDeviceId,
            ) ||
            (sourceSessionId != null &&
                selected['Id']?.toString() == sourceSessionId))) {
      _syncSelectionUiForSnapshot(selected);
    }
    setState(() {});
  }

  List<String> _effectiveReplySessionIds() {
    if (_selfSessionIds.isNotEmpty) return _selfSessionIds;
    final serviceIds = _remoteSessions?.selfSessionIds;
    if (serviceIds != null && serviceIds.isNotEmpty) return serviceIds;
    final single = _selfSessionId;
    if (single != null && single.isNotEmpty) return [single];
    return const [];
  }

  static bool _sameIdList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void _maybeRequestQueueSync(
    Map<String, dynamic> session, {
    bool force = false,
  }) {
    if (!mounted || _suspended || !_sameAccount) return;
    final sessionId = session['Id']?.toString();
    final replyIds = _effectiveReplySessionIds();
    if (sessionId == null ||
        sessionId.isEmpty ||
        !RemoteQueueProtocol.supportsMoonfinQueueControl(session) ||
        session['NowPlayingItem'] is! Map) {
      if (_syncedSessionId != null && _syncedSessionId != sessionId) {
        _stopQueueSync();
      }
      return;
    }
    if (replyIds.isEmpty) {
      _logSync(
        'Queue sync deferred: self session ID not yet known '
        '(target=$sessionId)',
      );
      if (_syncedSessionId != null && _syncedSessionId != sessionId) {
        _stopQueueSync();
      }
      return;
    }

    if (_syncedSessionId != null && _syncedSessionId != sessionId) {
      _stopQueueSync();
    }

    final repliesChanged = !_sameIdList(replyIds, _syncedReplySessionIds);
    final serverQueue = RemoteQueueProtocol.parseServerNowPlayingQueue(session);
    final needsRetry =
        _syncedQueueFor(session) == null &&
        serverQueue.length <= 1 &&
        (force ||
            _lastSyncRequestAt == null ||
            DateTime.now().difference(_lastSyncRequestAt!) >=
                const Duration(seconds: 4));

    if (_syncedSessionId != sessionId ||
        force ||
        repliesChanged ||
        needsRetry) {
      _syncedSessionId = sessionId;
      _syncedReplySessionIds = List<String>.unmodifiable(replyIds);
      _lastSyncRequestAt = DateTime.now();
      _logSync(
        'Sending queue sync request: target=$sessionId '
        'replies=${replyIds.join(',')}',
      );
      unawaited(
        _sessionApi
            .sendGeneralCommand(
              sessionId,
              RemoteQueueProtocol.commandName,
              arguments: RemoteQueueProtocol.syncArgs(
                replySessionId: replyIds.first,
                replySessionIds: replyIds,
                targetSessionId: sessionId,
              ),
            )
            .catchError((Object e) {
              _logSync(
                'Queue sync request failed for target=$sessionId',
                level: LogLevel.warning,
                error: e,
              );
            }),
      );
    }
  }

  void _stopQueueSync() {
    final previous = _syncedSessionId;
    final replyIds = _syncedReplySessionIds.isNotEmpty
        ? _syncedReplySessionIds
        : _effectiveReplySessionIds();
    _syncedSessionId = null;
    _syncedReplySessionIds = const [];
    _lastSyncRequestAt = null;
    if (previous == null || previous.isEmpty || replyIds.isEmpty) {
      return;
    }
    unawaited(
      _sessionApi
          .sendGeneralCommand(
            previous,
            RemoteQueueProtocol.commandName,
            arguments: RemoteQueueProtocol.unsyncArgs(
              replySessionId: replyIds.first,
              replySessionIds: replyIds,
            ),
          )
          .catchError((Object e) {
            _logSync(
              'Queue unsync failed for target=$previous',
              level: LogLevel.warning,
              error: e,
            );
          }),
    );
  }

  List<RemoteQueueEntry> _effectiveQueueFor(Map<String, dynamic> session) {
    final sessionId = session['Id']?.toString();
    if (_optimisticQueue != null &&
        sessionId != null &&
        sessionId == _optimisticQueueSessionId) {
      return _optimisticQueue!;
    }
    return RemoteQueueProtocol.resolveQueue(
      session,
      syncedSnapshot: _syncedQueueFor(session),
    );
  }

  void _seedMetadataFromSessions(List<Map<String, dynamic>> sessions) {
    for (final session in sessions) {
      _seedMetadataFromSession(session);
    }
  }

  void _seedMetadataFromSession(Map<String, dynamic> session) {
    final nowPlaying = session['NowPlayingItem'];
    if (nowPlaying is Map) {
      _storeMetadataEntry(nowPlaying);
    }
    final fullItems = session['NowPlayingQueueFullItems'];
    if (fullItems is List) {
      for (final item in fullItems) {
        if (item is Map) {
          _storeMetadataEntry(item);
        }
      }
    }
  }

  void _storeMetadataEntry(Map raw) {
    final id = raw['Id']?.toString();
    final name = raw['Name']?.toString();
    if (id == null || id.isEmpty || name == null || name.isEmpty) return;
    final normId = RemoteQueueProtocol.normalizeId(id);
    final mapped = Map<String, dynamic>.from(raw);
    final existing = _itemMetadata[normId];
    if (existing == null) {
      _itemMetadata[normId] = mapped;
    } else {
      _itemMetadata[normId] = {...existing, ...mapped};
    }
  }

  Future<void> _hydrateQueueMetadata(Map<String, dynamic> session) async {
    if (!mounted || !_sameAccount) return;
    final queue = _effectiveQueueFor(session);
    final batch = <({String rawId, String normId})>[];
    final seenInBatch = <String>{};
    for (final entry in queue) {
      final normId = RemoteQueueProtocol.normalizeId(entry.itemId);
      if (normId.isEmpty ||
          _itemMetadata.containsKey(normId) ||
          _fetchingItemIds.contains(normId) ||
          _failedItemIds.contains(normId) ||
          !seenInBatch.add(normId)) {
        continue;
      }
      batch.add((rawId: entry.itemId, normId: normId));
      if (batch.length >= 50) break;
    }
    if (batch.isEmpty) return;

    for (final item in batch) {
      _fetchingItemIds.add(item.normId);
    }

    try {
      final client = GetIt.instance<MediaServerClient>();
      final result = await client.itemsApi.getItems(
        ids: [for (final item in batch) item.rawId],
        fields: 'PrimaryImageAspectRatio,BasicSyncInfo',
        enableUserData: false,
        enableTotalRecordCount: false,
      );
      if (!mounted || !_sameAccount) return;
      final returned = <String>{};
      final items = result['Items'];
      if (items is List) {
        for (final raw in items) {
          if (raw is Map) {
            _storeMetadataEntry(raw);
            final id = raw['Id']?.toString();
            if (id != null && id.isNotEmpty) {
              returned.add(RemoteQueueProtocol.normalizeId(id));
            }
          }
        }
      }
      for (final item in batch) {
        if (!returned.contains(item.normId)) {
          _failedItemIds.add(item.normId);
        }
      }
    } catch (_) {
      for (final item in batch) {
        _failedItemIds.add(item.normId);
      }
    } finally {
      for (final item in batch) {
        _fetchingItemIds.remove(item.normId);
      }
      if (mounted && _sameAccount) {
        setState(() {});
        final selected = _selectedSession;
        if (selected != null) {
          final hasMore = _effectiveQueueFor(selected).any((entry) {
            final normId = RemoteQueueProtocol.normalizeId(entry.itemId);
            return normId.isNotEmpty &&
                !_itemMetadata.containsKey(normId) &&
                !_fetchingItemIds.contains(normId) &&
                !_failedItemIds.contains(normId);
          });
          if (hasMore) {
            unawaited(_hydrateQueueMetadata(selected));
          }
        }
      }
    }
  }

  Future<void> _enqueueQueueMutation(
    String sessionId,
    Future<void> Function() action,
  ) {
    final completer = Completer<void>();
    _queueMutationChain = _queueMutationChain.then((_) async {
      var decremented = false;
      try {
        if (!mounted ||
            _suspended ||
            !_sameAccount ||
            _selectedSession?['Id']?.toString() != sessionId) {
          return;
        }
        await action();
        await Future.delayed(const Duration(milliseconds: 250));
        if (mounted) {
          _pendingQueueMutations = (_pendingQueueMutations - 1).clamp(0, 999);
          decremented = true;
          await _refresh();
        }
      } catch (error) {
        if (mounted) {
          setState(() {
            _optimisticQueue = null;
            _optimisticQueueSessionId = null;
          });
          final l10n = AppLocalizations.of(context);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                l10n.remoteCommandFailed(describeError(error, l10n)),
              ),
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
          );
        }
      } finally {
        if (!decremented) {
          _pendingQueueMutations = (_pendingQueueMutations - 1).clamp(0, 999);
        }
        if (mounted &&
            _pendingQueueMutations == 0 &&
            _selectedSession?['Id']?.toString() != _optimisticQueueSessionId) {
          setState(() {
            _optimisticQueue = null;
            _optimisticQueueSessionId = null;
          });
        }
        completer.complete();
      }
    });
    return completer.future;
  }

  Future<void> _jumpToQueueItem(
    int index,
    RemoteQueueEntry entry,
    List<RemoteQueueEntry> queue,
  ) async {
    final session = _selectedSession;
    final sessionId = session?['Id']?.toString();
    if (session == null || sessionId == null) return;
    final allItemIds = [for (final item in queue) item.itemId];
    await _run(() async {
      final remoteSessions = _remoteSessions;
      if (remoteSessions != null) {
        await remoteSessions.jumpToQueueItem(
          session,
          playlistItemId: entry.playlistItemId,
          index: index,
          allItemIds: allItemIds,
        );
      } else if (RemoteQueueProtocol.supportsMoonfinQueueControl(session)) {
        await _sessionApi.sendGeneralCommand(
          sessionId,
          RemoteQueueProtocol.commandName,
          arguments: RemoteQueueProtocol.jumpArgs(
            playlistItemId: entry.playlistItemId,
            index: index,
          ),
        );
      } else if (allItemIds.isNotEmpty && allItemIds.length <= 100) {
        await _sessionApi.sendPlayCommand(
          sessionId,
          playCommand: 'PlayNow',
          itemIds: allItemIds,
          startIndex: index.clamp(0, allItemIds.length - 1),
        );
      }
    });
  }

  Future<void> _removeQueueItem(int index, RemoteQueueEntry entry) async {
    final session = _selectedSession;
    final sessionId = session?['Id']?.toString();
    if (session == null ||
        sessionId == null ||
        !RemoteQueueProtocol.supportsMoonfinQueueControl(session)) {
      return;
    }
    final currentQueue = List<RemoteQueueEntry>.of(_effectiveQueueFor(session));
    if (index < 0 || index >= currentQueue.length) return;
    final nextQueue = List<RemoteQueueEntry>.of(currentQueue)..removeAt(index);

    setState(() {
      _queueMutationSeq++;
      _pendingQueueMutations++;
      _optimisticQueue = nextQueue;
      _optimisticQueueSessionId = sessionId;
    });

    await _enqueueQueueMutation(sessionId, () async {
      final remoteSessions = _remoteSessions;
      if (remoteSessions != null) {
        await remoteSessions.removeQueueItem(
          session,
          playlistItemId: entry.playlistItemId,
          index: index,
        );
      } else {
        await _sessionApi.sendGeneralCommand(
          sessionId,
          RemoteQueueProtocol.commandName,
          arguments: RemoteQueueProtocol.removeArgs(
            playlistItemId: entry.playlistItemId,
            index: index,
          ),
        );
      }
    });
  }

  Future<void> _onReorderQueue(int oldIndex, int newIndex) async {
    final session = _selectedSession;
    final sessionId = session?['Id']?.toString();
    if (session == null ||
        sessionId == null ||
        !RemoteQueueProtocol.supportsMoonfinQueueControl(session)) {
      return;
    }
    final currentQueue = List<RemoteQueueEntry>.of(_effectiveQueueFor(session));
    if (oldIndex < 0 || oldIndex >= currentQueue.length) return;
    var targetIndex = newIndex.clamp(0, currentQueue.length);
    if (targetIndex > oldIndex) targetIndex -= 1;
    targetIndex = targetIndex.clamp(0, currentQueue.length - 1);
    if (oldIndex == targetIndex) return;

    final moved = currentQueue.removeAt(oldIndex);
    currentQueue.insert(targetIndex, moved);

    setState(() {
      _queueMutationSeq++;
      _pendingQueueMutations++;
      _optimisticQueue = currentQueue;
      _optimisticQueueSessionId = sessionId;
    });

    await _enqueueQueueMutation(sessionId, () async {
      final remoteSessions = _remoteSessions;
      if (remoteSessions != null) {
        await remoteSessions.reorderQueueItem(
          session,
          playlistItemId: moved.playlistItemId,
          fromIndex: oldIndex,
          targetIndex: targetIndex,
        );
      } else {
        await _sessionApi.sendGeneralCommand(
          sessionId,
          RemoteQueueProtocol.commandName,
          arguments: RemoteQueueProtocol.reorderArgs(
            playlistItemId: moved.playlistItemId,
            index: oldIndex,
            targetIndex: targetIndex,
          ),
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final selected = _selectedSession;
    final selectedQueue = selected == null
        ? const <RemoteQueueEntry>[]
        : _effectiveQueueFor(selected);
    final showModeToggle =
        selected != null &&
        (selected['NowPlayingItem'] != null || selectedQueue.isNotEmpty);

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.85,
      minChildSize: 0.3,
      maxChildSize: 0.95,
      builder: (context, scrollController) => Container(
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        ),
        child: Column(
          children: [
            Container(
              margin: const EdgeInsets.symmetric(vertical: 10),
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: theme.colorScheme.outlineVariant,
                borderRadius: AppRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Row(
                children: [
                  Icon(
                    Icons.settings_remote_rounded,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 10),
                  Text(
                    l10n.remoteControlTitle,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const Spacer(),
                  if (_busy)
                    const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                ],
              ),
            ),
            if (showModeToggle)
              _buildModeToggle(theme, l10n, selectedQueue.length),
            const Divider(height: 1),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            l10n.remoteFailedToLoadSessions,
                            style: theme.textTheme.bodySmall,
                          ),
                          const SizedBox(height: 8),
                          TextButton(onPressed: _load, child: Text(l10n.retry)),
                        ],
                      ),
                    )
                  : _sessions.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.devices_other,
                            size: 48,
                            color: theme.colorScheme.outline,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            l10n.remoteNoSessions,
                            style: theme.textTheme.bodyMedium,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            l10n.remoteStartPlayback,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.outline,
                            ),
                          ),
                        ],
                      ),
                    )
                  : (_showQueue && selected != null)
                  ? _buildQueueTab(
                      theme,
                      l10n,
                      scrollController,
                      selected,
                      selectedQueue,
                    )
                  : ListView(
                      controller: scrollController,
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                      children: [
                        ..._sessions.map(_buildSessionTile),
                        if (selected != null) ...[
                          const SizedBox(height: 16),
                          ..._buildControls(theme),
                        ],
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildModeToggle(
    ThemeData theme,
    AppLocalizations l10n,
    int queueCount,
  ) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.4),
          borderRadius: AppRadius.circular(12),
        ),
        child: Row(
          children: [
            Expanded(
              child: _ModeTabButton(
                key: const ValueKey('remote-tab-remote'),
                icon: Icons.settings_remote_rounded,
                label: l10n.remote,
                selected: !_showQueue,
                onTap: () {
                  if (_showQueue) setState(() => _showQueue = false);
                },
              ),
            ),
            Expanded(
              child: _ModeTabButton(
                key: const ValueKey('remote-tab-queue'),
                icon: Icons.queue_music_rounded,
                label: '${l10n.audiobookQueue} ($queueCount)',
                selected: _showQueue,
                onTap: () {
                  if (!_showQueue) {
                    setState(() {
                      _showQueue = true;
                      _pendingScrollToCurrent = true;
                    });
                    final selected = _selectedSession;
                    if (selected != null) {
                      _maybeRequestQueueSync(
                        selected,
                        force: _syncedQueueFor(selected) == null,
                      );
                      unawaited(_hydrateQueueMetadata(selected));
                    }
                  }
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSessionTile(Map<String, dynamic> session) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final sessionId = session['Id']?.toString();
    final isSelected = _selectedSession?['Id'] == sessionId;
    final userName = session['UserName'] as String? ?? l10n.unknownUser;
    final client = session['Client'] as String? ?? '';
    final device = session['DeviceName'] as String? ?? '';
    final nowPlaying = session['NowPlayingItem'] as Map<String, dynamic>?;
    final playState = session['PlayState'] as Map<String, dynamic>?;
    final isPaused = playState?['IsPaused'] as bool? ?? false;
    final runTimeTicks = (nowPlaying?['RunTimeTicks'] as num?)?.toDouble() ?? 0;
    final positionTicks =
        (playState?['PositionTicks'] as num?)?.toDouble() ?? 0;
    final progress = (nowPlaying != null && runTimeTicks > 0)
        ? (positionTicks / runTimeTicks).clamp(0.0, 1.0)
        : null;

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: isSelected
            ? theme.colorScheme.primaryContainer.withValues(alpha: 0.35)
            : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.3),
        borderRadius: AppRadius.circular(14),
        child: InkWell(
          borderRadius: AppRadius.circular(14),
          onTap: () {
            final nextSelected = isSelected ? null : session;
            setState(() {
              _cancelNavigation();
              _cancelVolume();
              _appliedInitialSelection = true;
              _selectedSession = nextSelected;
              // Another device has its own volume and position, so what was held
              // for the last one doesn't carry over.
              _volume = null;
              _volumeSessionId = null;
              _seekPosition = null;
              _optimisticQueue = null;
              _optimisticQueueSessionId = null;
              _expandedFromSync = false;
              if (nextSelected == null) {
                _showQueue = false;
              } else {
                _seedMetadataFromSession(nextSelected);
                if (_showQueue) _pendingScrollToCurrent = true;
              }
            });
            _remoteSessions?.selectSession(nextSelected);
            if (nextSelected == null) {
              _stopQueueSync();
            } else {
              _maybeRequestQueueSync(nextSelected);
              unawaited(_hydrateQueueMetadata(nextSelected));
            }
          },
          child: Container(
            decoration: BoxDecoration(
              borderRadius: AppRadius.circular(14),
              border: Border.all(
                color: isSelected
                    ? theme.colorScheme.primary.withValues(alpha: 0.6)
                    : theme.colorScheme.outlineVariant.withValues(alpha: 0.4),
                width: isSelected ? 1.5 : 1,
              ),
            ),
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    CircleAvatar(
                      radius: 16,
                      backgroundColor: theme.colorScheme.primaryContainer,
                      child: Text(
                        userName.isNotEmpty ? userName[0].toUpperCase() : '?',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: theme.colorScheme.onPrimaryContainer,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  userName,
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              const SizedBox(width: 6),
                              _platformIcon(client, theme),
                            ],
                          ),
                          Text(
                            nowPlaying != null
                                ? (nowPlaying['Name'] as String? ??
                                      l10n.unknownItem)
                                : '$client · $device',
                            style: theme.textTheme.bodySmall,
                            overflow: TextOverflow.ellipsis,
                            maxLines: 1,
                          ),
                        ],
                      ),
                    ),
                    if (nowPlaying != null)
                      Icon(
                        isPaused
                            ? Icons.pause_circle_filled
                            : Icons.play_circle_filled,
                        size: 20,
                        color: isPaused
                            ? theme.colorScheme.outline
                            : theme.colorScheme.primary,
                      ),
                    if (isSelected)
                      Padding(
                        padding: const EdgeInsets.only(left: 6),
                        child: Icon(
                          Icons.check_circle,
                          size: 18,
                          color: theme.colorScheme.primary,
                        ),
                      ),
                  ],
                ),
                if (progress != null) ...[
                  const SizedBox(height: 6),
                  Padding(
                    padding: const EdgeInsets.only(left: 42),
                    child: ClipRRect(
                      borderRadius: AppRadius.circular(999),
                      child: LinearProgressIndicator(
                        value: progress,
                        minHeight: 3,
                        backgroundColor:
                            theme.colorScheme.surfaceContainerHighest,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _buildControls(ThemeData theme) {
    final l10n = AppLocalizations.of(context);
    final session = _selectedSession!;
    final nowPlaying = session['NowPlayingItem'] as Map<String, dynamic>?;
    final playState = session['PlayState'] as Map<String, dynamic>?;
    final isPaused = playState?['IsPaused'] as bool? ?? false;
    final isMuted = playState?['IsMuted'] as bool? ?? false;
    final positionTicks = (playState?['PositionTicks'] as num?)?.toInt();
    final runtimeTicks = (nowPlaying?['RunTimeTicks'] as num?)?.toInt();
    final volumeLevel = (playState?['VolumeLevel'] as num?)?.toDouble();
    final supportsSetVolume = _supportsCommand(session, 'SetVolume');
    final navigation = <Widget>[
      if ([
        'MoveUp',
        'MoveDown',
        'MoveLeft',
        'MoveRight',
        'Select',
      ].any((command) => _supportsCommand(session, command)))
        RemoteNavigationPad(
          supports: (command) => _supportsCommand(session, command),
          onCommand: _sendNavigation,
        ),
      Wrap(
        alignment: WrapAlignment.center,
        spacing: 12,
        children: [
          if (_supportsCommand(session, 'Back'))
            TextButton.icon(
              key: const ValueKey('remote-Back'),
              onPressed: () => _sendNavigation('Back'),
              icon: const Icon(Icons.arrow_back_rounded),
              label: Text(l10n.back),
            ),
          if (_supportsCommand(session, 'GoHome'))
            TextButton.icon(
              key: const ValueKey('remote-GoHome'),
              onPressed: () => _sendNavigation('GoHome'),
              icon: const Icon(Icons.home_outlined),
              label: Text(l10n.home),
            ),
          if (_supportsCommand(session, 'GoToSearch') &&
              _supportsCommand(session, 'SendString'))
            TextButton.icon(
              onPressed: _openSearch,
              icon: const Icon(Icons.search),
              label: Text(l10n.search),
            ),
        ],
      ),
    ];

    if (nowPlaying == null) {
      return [
        ...navigation,
        // These receivers use TV system volume independently of playback.
        // General session capabilities alone can't tell system volume apart
        // from a Core client's player-only volume or provide a fresh idle level.
        if (const {
          'moonfin for webos',
          'moonfin for tizen',
        }.contains(session['Client']?.toString().toLowerCase()))
          _buildIdleVolume(session, l10n),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 28),
          child: Center(
            child: Column(
              children: [
                Icon(Icons.tv_off, size: 40, color: theme.colorScheme.outline),
                const SizedBox(height: 8),
                Text(
                  l10n.remoteNothingPlaying,
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
          ),
        ),
      ];
    }

    final queue = _effectiveQueueFor(session);
    final currentIndex = RemoteQueueProtocol.resolveCurrentQueueIndex(
      session,
      queue,
      syncedSnapshot: _syncedQueueFor(session),
    );

    return [
      ...navigation,
      _buildNowPlayingCard(theme, nowPlaying, positionTicks, runtimeTicks),
      if (queue.isNotEmpty) ...[
        const SizedBox(height: 12),
        _buildQueuePreviewCard(theme, l10n, session, queue, currentIndex),
      ],
      const SizedBox(height: 18),
      _buildTransportRow(theme, isPaused),
      const SizedBox(height: 18),
      _buildVolumeRow(theme, l10n, isMuted, volumeLevel, supportsSetVolume),
      const SizedBox(height: 14),
      _buildStopButton(theme, l10n),
    ];
  }

  Widget _buildQueuePreviewCard(
    ThemeData theme,
    AppLocalizations l10n,
    Map<String, dynamic> session,
    List<RemoteQueueEntry> queue,
    int currentIndex,
  ) {
    final posLabel = currentIndex >= 0
        ? '${currentIndex + 1} / ${queue.length}'
        : '${queue.length}';
    String? nextTitle;
    if (currentIndex >= 0 && currentIndex + 1 < queue.length) {
      final nextEntry = queue[currentIndex + 1];
      final meta =
          _itemMetadata[RemoteQueueProtocol.normalizeId(nextEntry.itemId)];
      nextTitle = meta?['Name']?.toString();
    }

    return Material(
      color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.35),
      borderRadius: AppRadius.circular(14),
      child: InkWell(
        key: const ValueKey('remote-open-queue'),
        borderRadius: AppRadius.circular(14),
        onTap: () {
          setState(() {
            _showQueue = true;
            _pendingScrollToCurrent = true;
          });
          _maybeRequestQueueSync(
            session,
            force: _syncedQueueFor(session) == null,
          );
          unawaited(_hydrateQueueMetadata(session));
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: AppRadius.circular(14),
            border: Border.fromBorderSide(
              ThemeRegistry.active.borders.chipBorder,
            ),
          ),
          child: Row(
            children: [
              Icon(
                Icons.queue_music_rounded,
                size: 20,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${l10n.playerQueue} · $posLabel',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (nextTitle != null && nextTitle.isNotEmpty)
                      Text(
                        '${l10n.upNext}: $nextTitle',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                color: theme.colorScheme.outline,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildQueueTab(
    ThemeData theme,
    AppLocalizations l10n,
    ScrollController scrollController,
    Map<String, dynamic> session,
    List<RemoteQueueEntry> queue,
  ) {
    final currentIndex = RemoteQueueProtocol.resolveCurrentQueueIndex(
      session,
      queue,
      syncedSnapshot: _syncedQueueFor(session),
    );
    final canEdit = RemoteQueueProtocol.supportsMoonfinQueueControl(session);
    final playState = session['PlayState'] as Map<String, dynamic>?;
    final isPaused = playState?['IsPaused'] as bool? ?? false;
    final hasNowPlaying = session['NowPlayingItem'] is Map;

    if (_pendingScrollToCurrent && currentIndex >= 0 && queue.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_showQueue || !_pendingScrollToCurrent) return;
        _pendingScrollToCurrent = false;
        _scrollToQueueIndex(scrollController, currentIndex, animate: false);
      });
    } else if (_pendingScrollToCurrent) {
      _pendingScrollToCurrent = false;
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
          child: Row(
            children: [
              Text(
                queue.isEmpty
                    ? '0 / 0'
                    : '${currentIndex >= 0 ? currentIndex + 1 : 0} / ${queue.length}',
                style: theme.textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const Spacer(),
              IconButton(
                icon: const Icon(Icons.skip_previous_rounded),
                tooltip: l10n.playerPreviousQueueItem,
                onPressed: queue.isNotEmpty
                    ? () => _sendPlayState('PreviousTrack')
                    : null,
              ),
              IconButton(
                icon: Icon(
                  isPaused ? Icons.play_arrow_rounded : Icons.pause_rounded,
                ),
                tooltip: isPaused ? l10n.play : l10n.pause,
                onPressed: hasNowPlaying
                    ? () => _sendPlayState('PlayPause')
                    : null,
              ),
              IconButton(
                icon: const Icon(Icons.skip_next_rounded),
                tooltip: l10n.playerNextQueueItem,
                onPressed: queue.isNotEmpty
                    ? () => _sendPlayState('NextTrack')
                    : null,
              ),
              if (currentIndex >= 0)
                IconButton(
                  icon: const Icon(Icons.my_location_rounded, size: 20),
                  tooltip: l10n.nowPlaying,
                  onPressed: () => _scrollToQueueIndex(
                    scrollController,
                    currentIndex,
                    animate: true,
                  ),
                ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: queue.isEmpty
              ? ListView(
                  controller: scrollController,
                  children: [
                    const SizedBox(height: 48),
                    Center(
                      child: Text(
                        l10n.queueIsEmpty,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.outline,
                        ),
                      ),
                    ),
                  ],
                )
              : canEdit
              ? ReorderableListView.builder(
                  scrollController: scrollController,
                  buildDefaultDragHandles: false,
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                  itemCount: queue.length,
                  onReorder: _onReorderQueue,
                  proxyDecorator: (child, index, animation) => Material(
                    color: Colors.transparent,
                    elevation: 6,
                    borderRadius: AppRadius.circular(12),
                    child: child,
                  ),
                  itemBuilder: (context, index) => _buildQueueRow(
                    theme,
                    l10n,
                    queue,
                    index,
                    currentIndex,
                    canEdit: true,
                  ),
                )
              : ListView.builder(
                  controller: scrollController,
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                  itemCount: queue.length,
                  itemBuilder: (context, index) => _buildQueueRow(
                    theme,
                    l10n,
                    queue,
                    index,
                    currentIndex,
                    canEdit: false,
                  ),
                ),
        ),
      ],
    );
  }

  void _scrollToQueueIndex(
    ScrollController controller,
    int index, {
    required bool animate,
  }) {
    if (!controller.hasClients || index < 0) return;
    const estimatedRowExtent = 76.0;
    final offset = (index * estimatedRowExtent).clamp(
      0.0,
      controller.position.maxScrollExtent,
    );
    if (animate) {
      unawaited(
        controller.animateTo(
          offset,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        ),
      );
    } else {
      controller.jumpTo(offset);
    }
  }

  Widget _buildQueueRow(
    ThemeData theme,
    AppLocalizations l10n,
    List<RemoteQueueEntry> queue,
    int index,
    int currentIndex, {
    required bool canEdit,
  }) {
    final entry = queue[index];
    final isCurrent = index == currentIndex;
    final meta = _itemMetadata[RemoteQueueProtocol.normalizeId(entry.itemId)];
    final title = (meta?['Name']?.toString().isNotEmpty ?? false)
        ? meta!['Name'].toString()
        : l10n.unknownItem;
    final subtitle = _queueItemSubtitle(l10n, meta);
    final isAudio =
        meta?['Type'] == 'Audio' ||
        meta?['Type'] == 'AudioBook' ||
        meta?['MediaType'] == 'Audio';
    final thumbUrl = _queueThumbnailUrl(entry, meta);
    final thumbWidth = isAudio ? 42.0 : 64.0;
    final thumbHeight = isAudio ? 42.0 : 36.0;

    return Padding(
      key: ValueKey(entry.playlistItemId),
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: isCurrent
            ? theme.colorScheme.primaryContainer.withValues(alpha: 0.35)
            : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.25),
        borderRadius: AppRadius.circular(12),
        child: InkWell(
          borderRadius: AppRadius.circular(12),
          onTap: isCurrent
              ? null
              : () => unawaited(_jumpToQueueItem(index, entry, queue)),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: AppRadius.circular(12),
              border: Border.all(
                color: isCurrent
                    ? theme.colorScheme.primary.withValues(alpha: 0.65)
                    : theme.colorScheme.outlineVariant.withValues(alpha: 0.35),
                width: isCurrent ? 1.5 : 1,
              ),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 26,
                  child: Center(
                    child: isCurrent
                        ? Icon(
                            Icons.equalizer_rounded,
                            size: 18,
                            color: theme.colorScheme.primary,
                          )
                        : Text(
                            '${index + 1}',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                  ),
                ),
                const SizedBox(width: 8),
                ClipRRect(
                  borderRadius: AppRadius.circular(6),
                  child: SizedBox(
                    width: thumbWidth,
                    height: thumbHeight,
                    child: thumbUrl == null
                        ? _queueThumbPlaceholder(theme, isAudio: isAudio)
                        : BoundedNetworkImage(
                            imageUrl: thumbUrl,
                            fit: BoxFit.cover,
                            errorBuilder: (_, _, _) =>
                                _queueThumbPlaceholder(theme, isAudio: isAudio),
                          ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: isCurrent
                              ? FontWeight.w700
                              : FontWeight.w600,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (subtitle.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ],
                  ),
                ),
                if (canEdit) ...[
                  if (!isCurrent)
                    IconButton(
                      key: ValueKey('queue-remove-${entry.playlistItemId}'),
                      tooltip: l10n.remove,
                      visualDensity: VisualDensity.compact,
                      icon: Icon(
                        Icons.close_rounded,
                        size: 18,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      onPressed: () =>
                          unawaited(_removeQueueItem(index, entry)),
                    ),
                  ReorderableDragStartListener(
                    index: index,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 8,
                      ),
                      child: Icon(
                        Icons.drag_handle_rounded,
                        size: 20,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _queueThumbPlaceholder(ThemeData theme, {required bool isAudio}) {
    return Container(
      color: theme.colorScheme.surfaceContainerHighest,
      alignment: Alignment.center,
      child: Icon(
        isAudio ? Icons.music_note_rounded : Icons.movie_outlined,
        size: 18,
        color: theme.colorScheme.outline,
      ),
    );
  }

  String _queueItemSubtitle(
    AppLocalizations l10n,
    Map<String, dynamic>? meta,
  ) {
    if (meta == null) return '';
    final type = meta['Type']?.toString();
    final parts = <String>[];
    if (type == 'Episode') {
      final series = meta['SeriesName']?.toString();
      if (series != null && series.isNotEmpty) parts.add(series);
      final season = (meta['ParentIndexNumber'] as num?)?.toInt();
      final episode = (meta['IndexNumber'] as num?)?.toInt();
      if (season != null && episode != null) {
        parts.add(l10n.seasonEpisodeLabel(season, episode));
      } else if (episode != null) {
        parts.add(l10n.episodeNumber(episode));
      }
    } else if (type == 'Audio' || type == 'AudioBook') {
      final artists = (meta['Artists'] as List?)
          ?.whereType<String>()
          .where((s) => s.isNotEmpty)
          .toList();
      final artist = (artists != null && artists.isNotEmpty)
          ? artists.join(', ')
          : meta['AlbumArtist']?.toString();
      if (artist != null && artist.isNotEmpty) parts.add(artist);
      final album = meta['Album']?.toString();
      if (album != null && album.isNotEmpty) parts.add(album);
    } else {
      if (type == 'Movie') parts.add(l10n.movie);
      final year = (meta['ProductionYear'] as num?)?.toInt();
      if (year != null) parts.add('$year');
    }
    final runtimeTicks = (meta['RunTimeTicks'] as num?)?.toInt();
    if (runtimeTicks != null && runtimeTicks > 0) {
      parts.add(_ticksToTime(runtimeTicks));
    }
    return parts.join(' · ');
  }

  String? _queueThumbnailUrl(
    RemoteQueueEntry entry,
    Map<String, dynamic>? meta,
  ) {
    final imageTags = meta?['ImageTags'];
    final hasPrimary = imageTags is Map && imageTags['Primary'] != null;
    final seriesId = meta?['SeriesId']?.toString();
    final targetId = (!hasPrimary &&
            meta?['Type'] == 'Episode' &&
            seriesId != null &&
            seriesId.isNotEmpty)
        ? seriesId
        : entry.itemId;
    if (targetId.isEmpty) return null;
    try {
      return GetIt.instance<MediaServerClient>().imageApi.getPrimaryImageUrl(
        targetId,
        maxHeight: 160,
      );
    } catch (_) {
      return null;
    }
  }

  Widget _buildIdleVolume(Map<String, dynamic> session, AppLocalizations l10n) {
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 16,
      children: [
        if (_supportsCommand(session, 'VolumeDown'))
          IconButton(
            tooltip: l10n.sessionVolumeDown,
            onPressed: () => _sendVolume('VolumeDown'),
            icon: const Icon(Icons.volume_down_rounded),
          ),
        if (_supportsCommand(session, 'ToggleMute'))
          IconButton(
            tooltip: l10n.shortcutMute,
            onPressed: () => _sendVolume('ToggleMute'),
            icon: const Icon(Icons.volume_off_outlined),
          ),
        if (_supportsCommand(session, 'VolumeUp'))
          IconButton(
            tooltip: l10n.sessionVolumeUp,
            onPressed: () => _sendVolume('VolumeUp'),
            icon: const Icon(Icons.volume_up_rounded),
          ),
      ],
    );
  }

  Widget _buildNowPlayingCard(
    ThemeData theme,
    Map<String, dynamic> nowPlaying,
    int? positionTicks,
    int? runtimeTicks,
  ) {
    final title = nowPlaying['Name'] as String? ?? '';
    final series = nowPlaying['SeriesName'] as String?;
    final year = (nowPlaying['ProductionYear'] as num?)?.toInt();
    final subtitle = series ?? (year != null ? '$year' : null);
    final posterUrl = _posterUrlFor(nowPlaying);
    final hasSeek =
        positionTicks != null && runtimeTicks != null && runtimeTicks > 0;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.4),
        borderRadius: AppRadius.circular(16),
        border: Border.fromBorderSide(ThemeRegistry.active.borders.chipBorder),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: AppRadius.circular(8),
            child: SizedBox(
              width: 56,
              height: 84,
              child: posterUrl == null
                  ? _posterPlaceholder(theme)
                  : BoundedNetworkImage(
                      imageUrl: posterUrl,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => _posterPlaceholder(theme),
                    ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.outline,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
                const SizedBox(height: 10),
                if (hasSeek) _buildSeekBar(theme, positionTicks, runtimeTicks),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _posterPlaceholder(ThemeData theme) {
    return Container(
      color: theme.colorScheme.surfaceContainerHighest,
      alignment: Alignment.center,
      child: Icon(
        Icons.movie_outlined,
        color: theme.colorScheme.outline,
        size: 24,
      ),
    );
  }

  Widget _buildSeekBar(ThemeData theme, int positionTicks, int runtimeTicks) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 3,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
            padding: EdgeInsets.zero,
          ),
          child: Slider(
            value: (_seekPosition ?? positionTicks / runtimeTicks).clamp(
              0.0,
              1.0,
            ),
            onChanged: (v) => setState(() => _seekPosition = v),
            onChangeEnd: (v) {
              final target = (v * runtimeTicks).round();
              _seekPosition = null;
              _sendPlayState('Seek', seekTicks: target);
            },
          ),
        ),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              _ticksToTime(positionTicks),
              style: theme.textTheme.labelSmall,
            ),
            Text(_ticksToTime(runtimeTicks), style: theme.textTheme.labelSmall),
          ],
        ),
      ],
    );
  }

  Widget _buildTransportRow(ThemeData theme, bool isPaused) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        _TransportButton(
          icon: Icons.skip_previous_rounded,
          onTap: () => _sendPlayState('PreviousTrack'),
        ),
        const SizedBox(width: 18),
        _TransportButton(
          icon: Icons.replay_10_rounded,
          onTap: () => _sendPlayState('Rewind'),
        ),
        const SizedBox(width: 18),
        _PrimaryTransportButton(
          icon: isPaused ? Icons.play_arrow_rounded : Icons.pause_rounded,
          onTap: () => _sendPlayState('PlayPause'),
        ),
        const SizedBox(width: 18),
        _TransportButton(
          icon: Icons.forward_10_rounded,
          onTap: () => _sendPlayState('FastForward'),
        ),
        const SizedBox(width: 18),
        _TransportButton(
          icon: Icons.skip_next_rounded,
          onTap: () => _sendPlayState('NextTrack'),
        ),
      ],
    );
  }

  Widget _buildVolumeRow(
    ThemeData theme,
    AppLocalizations l10n,
    bool isMuted,
    double? volumeLevel,
    bool supportsSetVolume,
  ) {
    final session = _selectedSession!;
    final mute = isMuted ? 'Unmute' : 'Mute';
    final muteCommand = _supportsCommand(session, mute)
        ? mute
        : _supportsCommand(session, 'ToggleMute')
        ? 'ToggleMute'
        : null;
    if (!supportsSetVolume) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (muteCommand != null)
            _ControlButton(
              icon: isMuted
                  ? Icons.volume_off_rounded
                  : Icons.volume_up_rounded,
              label: isMuted ? l10n.unmute : l10n.mute,
              onTap: () => _sendVolume(muteCommand),
            ),
          const SizedBox(width: 8),
          if (_supportsCommand(session, 'VolumeDown'))
            _ControlButton(
              icon: Icons.volume_down_rounded,
              label: l10n.sessionVolumeDown,
              onTap: () => _sendVolume('VolumeDown'),
            ),
          const SizedBox(width: 8),
          if (_supportsCommand(session, 'VolumeUp'))
            _ControlButton(
              icon: Icons.volume_up_rounded,
              label: l10n.sessionVolumeUp,
              onTap: () => _sendVolume('VolumeUp'),
            ),
        ],
      );
    }

    final value = (_volume ?? volumeLevel ?? 100).clamp(0.0, 100.0);
    final IconData volumeIcon;
    if (isMuted || value == 0) {
      volumeIcon = Icons.volume_off_rounded;
    } else if (value < 50) {
      volumeIcon = Icons.volume_down_rounded;
    } else {
      volumeIcon = Icons.volume_up_rounded;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: AppRadius.circular(14),
        border: Border.fromBorderSide(ThemeRegistry.active.borders.chipBorder),
      ),
      child: Row(
        children: [
          IconButton(
            visualDensity: VisualDensity.compact,
            icon: Icon(volumeIcon),
            color: theme.colorScheme.onSurfaceVariant,
            tooltip: isMuted ? l10n.unmute : l10n.mute,
            onPressed: muteCommand == null
                ? null
                : () => _sendVolume(muteCommand),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
              ),
              child: Slider(
                min: 0,
                max: 100,
                value: value,
                onChanged: (v) => setState(() {
                  if (!_volumeDragging) {
                    _volumeRequest++;
                    _volumeRefreshTimer?.cancel();
                    _volumeConfirmationTimer?.cancel();
                  }
                  _volume = v;
                  _volumeSessionId = _selectedSession?['Id']?.toString();
                  _volumeDragging = true;
                }),
                onChangeEnd: (v) {
                  _sendVolume('SetVolume', volume: v.round());
                },
              ),
            ),
          ),
          SizedBox(
            width: 36,
            child: Text(
              '${value.round()}%',
              textAlign: TextAlign.end,
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStopButton(ThemeData theme, AppLocalizations l10n) {
    return Center(
      child: TextButton.icon(
        onPressed: () => _sendPlayState('Stop'),
        icon: const Icon(Icons.stop_rounded, size: 18),
        label: Text(l10n.stop),
        style: TextButton.styleFrom(
          foregroundColor: theme.colorScheme.error,
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
          shape: RoundedRectangleBorder(
            borderRadius: AppRadius.circular(12),
            side: BorderSide(
              color: theme.colorScheme.error.withValues(alpha: 0.4),
            ),
          ),
        ),
      ),
    );
  }

  String _ticksToTime(int ticks) {
    final duration = Duration(microseconds: ticks ~/ 10);
    final h = duration.inHours;
    final m = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  bool _supportsCommand(Map<String, dynamic> session, String command) {
    final capabilities = session['Capabilities'];
    final commands =
        session['SupportedCommands'] ??
        (capabilities is Map ? capabilities['SupportedCommands'] : null);
    return commands is List && commands.whereType<String>().contains(command);
  }

  String? _posterUrlFor(Map<String, dynamic> nowPlaying) {
    final id = nowPlaying['Id']?.toString();
    if (id == null || id.isEmpty) return null;
    try {
      return GetIt.instance<MediaServerClient>().imageApi.getPrimaryImageUrl(
        id,
        maxHeight: 300,
      );
    } catch (_) {
      return null;
    }
  }

  Widget _platformIcon(String client, ThemeData theme) {
    final lc = client.toLowerCase();
    final IconData icon;
    if (lc.contains('android tv') ||
        lc.contains('fire tv') ||
        lc.contains('apple tv') ||
        lc.contains('roku')) {
      icon = Icons.tv;
    } else if (lc.contains('android')) {
      icon = Icons.android;
    } else if (lc.contains('ios') ||
        lc.contains('iphone') ||
        lc.contains('ipad') ||
        lc.contains('apple')) {
      icon = Icons.phone_iphone;
    } else if (lc.contains('web') || lc.contains('browser')) {
      icon = Icons.language;
    } else {
      icon = Icons.devices_other;
    }
    return Icon(icon, size: 13, color: theme.colorScheme.onSurfaceVariant);
  }
}

class _ModeTabButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _ModeTabButton({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fg = selected
        ? theme.colorScheme.onPrimaryContainer
        : theme.colorScheme.onSurfaceVariant;
    return Material(
      color: selected
          ? theme.colorScheme.primaryContainer
          : Colors.transparent,
      borderRadius: AppRadius.circular(10),
      child: InkWell(
        borderRadius: AppRadius.circular(10),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 17, color: fg),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: fg,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ControlButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  const _ControlButton({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fg = theme.colorScheme.onSurface;
    return InkWell(
      onTap: onTap,
      borderRadius: AppRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 28, color: fg),
            const SizedBox(height: 2),
            Text(label, style: theme.textTheme.labelSmall?.copyWith(color: fg)),
          ],
        ),
      ),
    );
  }
}

class _TransportButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback onTap;

  const _TransportButton({required this.icon, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkResponse(
      onTap: onTap,
      radius: 28,
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Icon(icon, size: 28, color: theme.colorScheme.onSurface),
      ),
    );
  }
}

class _PrimaryTransportButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback onTap;

  const _PrimaryTransportButton({required this.icon, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.primary,
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Icon(icon, size: 32, color: theme.colorScheme.onPrimary),
        ),
      ),
    );
  }
}
