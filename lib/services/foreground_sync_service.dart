import 'dart:io';

import 'package:danawallet/constants.dart';
import 'package:danawallet/generated/rust/api/wallet/frigate.dart'
    as frigate_api;
import 'package:danawallet/services/backend_apply_result.dart';
import 'package:danawallet/services/sync_task_handler.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:logger/logger.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// Outcome of a wallet start request against the platform foreground
/// service (B2.1): a live service is re-attached, never started twice.
enum ForegroundServiceStart { started, attached, failed }

/// Seam between the wallet and the platform foreground-service plugin.
/// The default adapter talks to flutter_foreground_task; unit tests
/// inject a counting fake via [ForegroundSyncService.serviceAdapter]
/// (see test/services/foreground_service_lifecycle_test.dart).
abstract interface class ForegroundServiceAdapter {
  /// Whether the foreground service is currently running.
  Future<bool> isRunning();

  /// Starts the service with the wallet's sync notification.
  /// Returns true when the service ends up running.
  Future<bool> startService();

  /// Stops the service. Only called after a live [isRunning] probe.
  Future<void> stopService();
}

class _PluginForegroundServiceAdapter implements ForegroundServiceAdapter {
  const _PluginForegroundServiceAdapter();

  @override
  Future<bool> isRunning() => FlutterForegroundTask.isRunningService;

  @override
  Future<bool> startService() async {
    final appInfo = await PackageInfo.fromPlatform();

    final result = await FlutterForegroundTask.startService(
      serviceId: 1000,
      notificationTitle: appInfo.appName,
      notificationText: ForegroundSyncService._foregroundNotificationText,
      callback: startCallback,
    );

    if (result is ServiceRequestFailure) {
      Logger().w(
        'Failed to start Android foreground service: ${result.error}',
      );
    }

    return result is ServiceRequestSuccess;
  }

  @override
  Future<void> stopService() => FlutterForegroundTask.stopService();
}

class ForegroundSyncService {
  static const String _notificationChannelId = 'dana_sync';
  static const String _notificationChannelName = 'Dana background sync';
  static const String _notificationChannelDescription =
      'Keeps your wallet up to date in the background';
  static const String _foregroundNotificationText =
      'Keeping your wallet up to date';

  static ForegroundServiceAdapter _adapter =
      const _PluginForegroundServiceAdapter();

  /// Test seam: replace the platform adapter with a counting fake so
  /// lifecycle calls (started/attached) can be asserted without a device.
  @visibleForTesting
  static set serviceAdapter(ForegroundServiceAdapter adapter) =>
      _adapter = adapter;

  @visibleForTesting
  static void resetServiceAdapter() =>
      _adapter = const _PluginForegroundServiceAdapter();

  /// Call once at app startup, before runApp().
  static void initialize() {
    FlutterForegroundTask.initCommunicationPort();
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: _notificationChannelId,
        channelName: _notificationChannelName,
        channelDescription: _notificationChannelDescription,
        onlyAlertOnce: true,
      ),
      iosNotificationOptions: const IOSNotificationOptions(),
      foregroundTaskOptions: synchronizationTaskOptions,
    );
  }

  /// Start the foreground service. Safe to call even if already running:
  /// a live service is re-attached ([ForegroundServiceStart.attached]),
  /// never started a second time. Does not block startup — await this
  /// fire-and-forget with unawaited().
  static Future<ForegroundServiceStart> start() async {
    if (await _adapter.isRunning()) {
      Logger().i('Android foreground service already running — re-attaching');
      return ForegroundServiceStart.attached;
    }

    final started = await _adapter.startService();

    if (started) {
      Logger().i('Android foreground service started');
      return ForegroundServiceStart.started;
    }

    return ForegroundServiceStart.failed;
  }

  static Future<void> stop() async {
    if (!await _adapter.isRunning()) return;
    await _adapter.stopService();
    Logger().i('Android foreground service stopped');
  }

  /// Ask the live foreground service to apply the committed backend.
  /// The service host stops its current scanner and starts the one the
  /// settings now name. Returns [BackendApplyResult.delivered] when the
  /// request was handed to a running service — the caller must not also
  /// start a scanner in this isolate. A not-delivered result names the
  /// reason (M-c: the caller surfaces the divergence, never silently
  /// drops it). Supersedes R11's requestFrigateRestart (owner ruling
  /// 2026-12-06): the swap covers both save directions, and a blindbit
  /// save now reaches the service too.
  static Future<BackendApplyResult> requestApplyBackend() async {
    if (!Platform.isAndroid) return BackendApplyResult.noService;
    if (!await FlutterForegroundTask.isRunningService) {
      return BackendApplyResult.noService;
    }
    FlutterForegroundTask.sendDataToTask({bgKeyApplyBackend: true});
    return BackendApplyResult.delivered;
  }
}

/// Wallet-reset teardown (t_113b55d2): a wallet reset or seed restore must
/// tear down the live frigate subscription, not leave it for the B1.3 wake
/// guard to swallow. The subscription's Rust half lives in process-wide
/// statics behind the fg-service isolate and SURVIVES the DB wipe; if it is
/// still held from the pre-reset checkpoint, the new wallet's
/// re-subscribe-from-0 is classified as a warm wake and dropped, and nothing
/// before the old checkpoint is ever replayed while the wallet looks healthy.
///
/// Both legs are unconditional:
///  - the platform foreground service is stopped regardless of the
///    orchestrator's `_running` bookkeeping (after an app restart the
///    orchestrator is not tracking the still-running service, and B2.1
///    re-attach would keep the stale writer);
///  - the Rust-held subscription is stopped from this isolate as
///    belt-and-braces (the static is process-wide, so this kills it even if
///    a surviving isolate's controller object lingers).
///
/// Idempotent: both stops no-op when there is nothing left to stop.
Future<void> teardownFrigateSyncStack() async {
  await ForegroundSyncService.stop();
  await frigate_api.stopFrigateSubscription();
}
