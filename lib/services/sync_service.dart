import 'dart:async';

import 'package:danawallet/constants.dart';
import 'package:flutter/foundation.dart';
import 'package:danawallet/services/foreground_sync_service.dart';
import 'package:danawallet/services/in_process_sync_service.dart';
import 'package:danawallet/states/chain_state.dart';
import 'package:danawallet/states/sync_progress_state.dart';
import 'package:danawallet/states/wallet_state.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:logger/logger.dart';

class SyncService {
  final ChainState _chainState;
  final SyncProgressState _syncProgress;
  final WalletState _walletState;

  /// Called when the background isolate sends [bgKeyFatalError]. The backend
  /// has already committed to the foreground-service path by the time this
  /// fires, so the caller must trigger a restart to recover into fallback mode.
  late Future<void> Function() onFatalError;

  bool _callbacksRegistered = false;

  // in case we are doing in-process syncing
  InProcessSyncService? _inProcessSyncService;

  SyncService({
    required ChainState chainState,
    required SyncProgressState syncProgress,
    required WalletState walletState,
  })  : _chainState = chainState,
        _syncProgress = syncProgress,
        _walletState = walletState;

  Future<bool> startForeground() async {
    if (!_callbacksRegistered) {
      FlutterForegroundTask.addTaskDataCallback(_onServiceData);
      _callbacksRegistered = true;
    }

    // B2.1: the outcome carries the lifecycle decision — a live service
    // was re-attached by ForegroundSyncService.start(), never re-started.
    final serviceStart = await ForegroundSyncService.start();

    if (serviceStart != ForegroundServiceStart.failed) {
      _chainState.startChainPoller(
        true,
        onTipUpdated: () async =>
            FlutterForegroundTask.sendDataToTask({bgKeySync: true}),
        shouldSkipTick: () => _syncProgress.isSyncing,
      );
      return true;
    }

    Logger().w('Foreground service unavailable');
    return false;
  }

  void startInProcess() {
    _inProcessSyncService = InProcessSyncService(
      syncProgress: _syncProgress,
      walletState: _walletState,
    );
    _chainState.startChainPoller(
      true,
      onTipUpdated: _inProcessSyncService!.trySync,
      shouldSkipTick: () => _syncProgress.isSyncing,
    );
    return;
  }

  /// test seam: deliver a data message exactly as the foreground-task plugin
  /// would from the background isolate (direct mirror of _onServiceData).
  /// Unit tests use this to pin the isolate-boundary refresh contract
  /// without spinning up the foreground service.
  @visibleForTesting
  void handleServiceData(Object data) => _onServiceData(data);

  void _onServiceData(Object data) {
    if (data is! Map) return;

    if (data[bgKeyFatalError] == true) {
      Logger().e('Background isolate reported a fatal error');
      unawaited(onFatalError());
    }

    // sync progress update
    if (data.containsKey(bgKeyStartHeight) &&
        data.containsKey(bgKeyEndHeight)) {
      int startHeight = (data[bgKeyStartHeight] as num).toInt();
      int endHeight = (data[bgKeyEndHeight] as num).toInt();
      _syncProgress.activate(startHeight, endHeight);
    } else if (data.containsKey(bgKeyComplete)) {
      bool success = data[bgKeyComplete] as bool;
      _syncProgress.deactivate(success);
    }

    // walletState update
    if (data.containsKey(bgKeyRefresh)) {
      final kind = RefreshKind.tryFromWire(data[bgKeyRefresh]);
      if (kind == null) {
        Logger().e('invalid bgKeyRefresh payload: ${data[bgKeyRefresh]}');
      } else {
        switch (kind) {
          case RefreshKind.full:
            unawaited(_walletState.refreshAfterSync(lastSyncOnly: false));
          case RefreshKind.lastSyncOnly:
            unawaited(_walletState.refreshAfterSync(lastSyncOnly: true));
        }
      }
    }

    // B4.5 (defect C): the service isolate forwarded the scanner's live
    // chain tip — adopt it so the UI tip tracks the chain without a restart.
    // Typed payload (ChainTipWire): anything but a positive int is dropped.
    if (data.containsKey(bgKeyChainTip)) {
      final tip = ChainTipWire.tryFromWire(data[bgKeyChainTip]);
      if (tip == null) {
        Logger().e('invalid bgKeyChainTip payload: ${data[bgKeyChainTip]}');
      } else {
        _chainState.applyServiceTip(tip);
      }
    }
  }

  Future<void> stop() async {
    _chainState.stopChainPoller();
    if (_inProcessSyncService != null) {
      // In-process path: SpWallet.interruptSync() targets the correct (main) isolate.
      await _syncProgress.interruptSync();
      _inProcessSyncService!.dispose();
      _inProcessSyncService = null;
    } else {
      // Foreground-service path: the sync runs in the BG isolate, so we must
      // send the interrupt via IPC and let it call SpWallet.interruptSync() there.
      // Wait for the resulting bgKeyComplete before stopping the service so the
      // BG isolate can finish cleanly rather than being killed mid-sync.
      FlutterForegroundTask.sendDataToTask({bgKeyInterrupt: true});
      await _syncProgress.waitForCompletion();
      await ForegroundSyncService.stop();
    }
  }
}
