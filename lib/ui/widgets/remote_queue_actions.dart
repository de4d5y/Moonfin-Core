import 'package:flutter/material.dart';
import 'package:get_it/get_it.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';

import '../../auth/repositories/user_repository.dart';
import '../../data/models/aggregated_item.dart';
import '../../data/services/cast/cast_service.dart';
import '../../data/services/cast/cast_target.dart';
import '../../data/services/media_server_client_factory.dart';
import '../../data/services/remote_control_session_service.dart';
import '../../l10n/app_localizations.dart';
import '../../util/server_url.dart';
import '../../util/signed_in_server_features.dart';
import '../util/error_message.dart';
import 'overlay_sheet.dart';

const Set<String> _directlyPlayableQueueTypes = {
  'Episode',
  'Movie',
  'Audio',
  'MusicVideo',
  'Video',
};

bool isDirectlyPlayableQueueType(String? type) =>
    type != null && _directlyPlayableQueueTypes.contains(type);

bool _itemBelongsToActiveServer(AggregatedItem item) {
  final getIt = GetIt.instance;
  if (!getIt.isRegistered<MediaServerClient>() ||
      !getIt.isRegistered<UserRepository>()) {
    return false;
  }
  final currentUser = getIt<UserRepository>().currentUser;
  if (currentUser != null && item.serverId == currentUser.serverId) {
    return true;
  }
  if (item.serverId.isEmpty) return true;
  try {
    final client = getIt<MediaServerClient>();
    return isStoredServer(
      item.serverId,
      serverId: currentUser?.serverId ?? '',
      baseUrl: client.baseUrl,
    );
  } catch (_) {
    return false;
  }
}

bool hasActiveRemoteQueueTarget(AggregatedItem item) {
  if (!isDirectlyPlayableQueueType(item.type)) return false;
  if (!itemServerSupports(item.serverId, (f) => f.supportsRemoteControl)) {
    return false;
  }
  if (!_itemBelongsToActiveServer(item)) return false;

  final getIt = GetIt.instance;
  if (getIt.isRegistered<RemoteControlSessionService>() &&
      getIt<RemoteControlSessionService>().hasActiveRemotePlayback) {
    return true;
  }
  if (getIt.isRegistered<CastService>()) {
    final cast = getIt<CastService>();
    if (cast.activeKindNotifier.value == CastTargetKind.jellyfinSession &&
        (cast.activeTargetNotifier.value?.id.isNotEmpty ?? false)) {
      return true;
    }
  }
  return false;
}

bool canQueueItemNext(AggregatedItem item) {
  if (!isDirectlyPlayableQueueType(item.type)) return false;
  if (hasActiveRemoteQueueTarget(item)) return true;
  if (GetIt.instance.isRegistered<PlaybackManager>() &&
      GetIt.instance<PlaybackManager>().queueService.currentItem != null) {
    return true;
  }
  return false;
}

Future<void> queueItemNext(BuildContext context, AggregatedItem item) =>
    _queueItemToTarget(context, item, playNext: true);

Future<void> queueItemLast(BuildContext context, AggregatedItem item) =>
    _queueItemToTarget(context, item, playNext: false);

Future<void> _queueItemToTarget(
  BuildContext context,
  AggregatedItem item, {
  required bool playNext,
}) async {
  final l10n = AppLocalizations.of(context);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final getIt = GetIt.instance;

  String? targetSessionId;
  String targetLabel = '';

  final remoteEligible =
      itemServerSupports(item.serverId, (f) => f.supportsRemoteControl) &&
      _itemBelongsToActiveServer(item);

  if (remoteEligible) {
    if (getIt.isRegistered<CastService>()) {
      final cast = getIt<CastService>();
      final castTarget = cast.activeTargetNotifier.value;
      if (cast.activeKindNotifier.value == CastTargetKind.jellyfinSession &&
          castTarget != null &&
          castTarget.id.isNotEmpty) {
        targetSessionId = castTarget.id;
        targetLabel = castTarget.title;
      }
    }

    if (targetSessionId == null &&
        getIt.isRegistered<RemoteControlSessionService>()) {
      final remoteSessions = getIt<RemoteControlSessionService>();
      final selected = remoteSessions.selectedSession;
      if (selected != null) {
        targetSessionId = selected['Id']?.toString();
        targetLabel = _sessionDeviceLabel(selected, l10n);
      } else {
        final playing = remoteSessions.playingSessions;
        if (playing.length == 1) {
          targetSessionId = playing.first['Id']?.toString();
          targetLabel = _sessionDeviceLabel(playing.first, l10n);
        } else if (playing.length > 1) {
          if (!context.mounted) return;
          final picked = await _pickRemoteSession(context, playing, l10n);
          if (picked == null) return;
          remoteSessions.selectSession(picked);
          targetSessionId = picked['Id']?.toString();
          targetLabel = _sessionDeviceLabel(picked, l10n);
        }
      }
    }
  }

  if (targetSessionId != null && targetSessionId.isNotEmpty) {
    try {
      if (getIt.isRegistered<RemoteControlSessionService>()) {
        final remoteSessions = getIt<RemoteControlSessionService>();
        if (playNext) {
          await remoteSessions.sendPlayNext(targetSessionId, [item.id]);
        } else {
          await remoteSessions.sendPlayLast(targetSessionId, [item.id]);
        }
      } else if (getIt.isRegistered<MediaServerClient>()) {
        final client =
            (getIt.isRegistered<MediaServerClientFactory>()
                ? getIt<MediaServerClientFactory>().getClientIfExists(
                    item.serverId,
                  )
                : null) ??
            getIt<MediaServerClient>();
        await client.sessionApi.sendPlayCommand(
          targetSessionId,
          playCommand: playNext ? 'PlayNext' : 'PlayLast',
          itemIds: [item.id],
        );
      }
      if (messenger != null && messenger.mounted) {
        final prefix = playNext ? l10n.upNext : l10n.audiobookQueue;
        final heading = targetLabel.isNotEmpty
            ? '$prefix · $targetLabel'
            : prefix;
        messenger.showSnackBar(
          SnackBar(content: Text('$heading: ${item.name}')),
        );
      }
    } catch (e) {
      if (messenger != null && messenger.mounted) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(l10n.remoteCommandFailed(describeError(e, l10n))),
          ),
        );
      }
    }
    return;
  }

  if (getIt.isRegistered<PlaybackManager>()) {
    final manager = getIt<PlaybackManager>();
    if (manager.queueService.currentItem != null) {
      if (playNext) {
        manager.queueService.insertNext(item);
      } else {
        manager.queueService.addToQueue(item);
      }
      if (messenger != null && messenger.mounted) {
        final prefix = playNext ? l10n.upNext : l10n.audiobookQueue;
        messenger.showSnackBar(
          SnackBar(content: Text('$prefix: ${item.name}')),
        );
      }
    }
  }
}

String _sessionDeviceLabel(
  Map<String, dynamic> session,
  AppLocalizations l10n,
) {
  final device = session['DeviceName']?.toString().trim() ?? '';
  if (device.isNotEmpty) return device;
  final client = session['Client']?.toString().trim() ?? '';
  if (client.isNotEmpty) return client;
  final user = session['UserName']?.toString().trim() ?? '';
  if (user.isNotEmpty) return user;
  return l10n.remotePlayback;
}

Future<Map<String, dynamic>?> _pickRemoteSession(
  BuildContext context,
  List<Map<String, dynamic>> sessions,
  AppLocalizations l10n,
) {
  return showFocusRestoringModalBottomSheet<Map<String, dynamic>>(
    context: context,
    useRootNavigator: true,
    showDragHandle: true,
    builder: (sheetCtx) {
      final theme = Theme.of(sheetCtx);
      return SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: Text(
                l10n.remoteControlTitle,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const Divider(height: 1),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: sessions.length,
                itemBuilder: (_, index) {
                  final session = sessions[index];
                  final label = _sessionDeviceLabel(session, l10n);
                  final client = session['Client']?.toString() ?? '';
                  final nowPlaying = session['NowPlayingItem'];
                  final nowPlayingName = nowPlaying is Map
                      ? nowPlaying['Name']?.toString()
                      : null;
                  final subtitleParts = [
                    if (nowPlayingName != null && nowPlayingName.isNotEmpty)
                      nowPlayingName,
                    if (client.isNotEmpty) client,
                  ];
                  return ListTile(
                    leading: Icon(
                      Icons.tv_rounded,
                      color: theme.colorScheme.primary,
                    ),
                    title: Text(label),
                    subtitle: subtitleParts.isNotEmpty
                        ? Text(
                            subtitleParts.join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          )
                        : null,
                    onTap: () => Navigator.of(sheetCtx).pop(session),
                  );
                },
              ),
            ),
          ],
        ),
      );
    },
  );
}
