// B1.7 one-host core (t_d6c43d2f): the app-isolate host in SyncService.
//
// Pins the seams the CORE card rewires (red tests written before the
// rewire; the full battery port is the TESTS card):
//   1. a fresh service writer claim means the app isolate starts NO scanner
//      — the service is the host (B2.1/B2.3);
//   2. no service claim: the app host acquires the writer lease and starts
//      the committed scanner (the app isolate is the fallback writer);
//   3. the app host stands down (stops its scanner, releases the lease)
//      when the service writer claims (B2.3 handoff);
//   4. applyBackend with the app host swaps the scanner, keeps the lease,
//      and reports `delivered` (B1.7 soak criterion 2);
//   5. applyBackend with no host and no live service names the divergence
//      (M-c: noService, never a discarded bool).
//
// The tests drive SyncService through its debug seams only — no foreground
// service, no Rust bridge, no network.
import 'dart:async';
import 'dart:io';

import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/repositories/writer_lease_repository.dart';
import 'package:danawallet/services/backend_apply_result.dart';
import 'package:danawallet/services/sync_service.dart';
import 'package:danawallet/services/sync_host.dart';
import 'package:danawallet/services/writer_lease.dart';
import 'package:danawallet/states/chain_state.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:danawallet/states/sync_progress_state.dart';
import 'package:danawallet/states/wallet_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'writer_lease_test.dart' as lease_helpers show cleanupTempDirs, openTestDb;

const _serviceId = WriterLease.serviceWriterId;
const _appId = WriterLease.appWriterId;

class _RecordingScanner implements SyncScanner {
  _RecordingScanner(this.scannerKind);

  final ChainBackendKind scannerKind;
  int starts = 0;
  int stops = 0;

  @override
  ChainBackendKind get kind => scannerKind;

  @override
  Future<void> start() async {
    starts++;
  }

  @override
  Future<void> stop({bool drain = true}) async {
    stops++;
  }

  @override
  Future<void> wake() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDownAll(lease_helpers.cleanupTempDirs);

  group('SyncService app-isolate host (B1.7)', () {
    Database? db;
    Directory? tmpDir;
    int clockMs = 1700000000000;

    setUp(() async {
      clockMs = 1700000000000;
      db = null;
      tmpDir = null;
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.withData(const {});
      await SettingsRepository.instance
          .setChainBackend(ChainBackendKind.blindbit);
    });

    Future<void> setUpDb() async {
      tmpDir = await Directory.systemTemp.createTemp('b17-svchofhost-');
      db = await lease_helpers.openTestDb();
      WriterLeaseRepository.testDatabaseOverride = () async => db!;
    }

    tearDown(() async {
      WriterLeaseRepository.testDatabaseOverride = null;
      await db?.close();
      if (tmpDir != null) {
        await tmpDir!.delete(recursive: true);
      }
    });

    SyncService service({
      required bool android,
      Future<bool> Function()? claimProbe,
      Future<bool> Function()? standDownProbe,
      required List<_RecordingScanner> built,
    }) =>
        SyncService(
          chainState: ChainState(),
          syncProgress: SyncProgressState.create(),
          walletState: WalletState.create(),
          frigateState: FrigateState(),
          debugIsAndroid: android,
          debugServiceClaimProbe: claimProbe,
          debugBuildScanner: (kind, _) {
            final scanner = _RecordingScanner(kind);
            built.add(scanner);
            return scanner;
          },
          debugStandDownProbe: standDownProbe,
        );

    test(
        'a fresh service writer claim: the app isolate starts no scanner '
        '(the service is the host)', () async {
      await setUpDb();
      final built = <_RecordingScanner>[];
      final svc = service(
        android: true,
        claimProbe: () async => true,
        built: built,
      );

      await svc.startInProcess();

      expect(svc.debugAppHostRunning, isFalse,
          reason: 'B2.1: the service holds the writer lease — the app starts '
              'no scanner and stays read-only');
      expect(built, isEmpty);
    });

    test(
        'no service claim: the app host acquires the lease and starts the '
        'committed scanner (fallback writer)', () async {
      await setUpDb();
      final built = <_RecordingScanner>[];
      final svc = service(
        android: true,
        claimProbe: () async => false,
        built: built,
      );

      await svc.startInProcess();

      expect(svc.debugAppHostRunning, isTrue);
      expect(built, hasLength(1));
      expect(built.last.kind, ChainBackendKind.blindbit);
      expect(built.last.starts, 1);

      final row = await WriterLeaseRepository.instance.read();
      expect(row!.writerId, _appId,
          reason: 'the app host is the fallback writer under the app '
              'identity (B2.3)');
    });

    test('the app host stands down when the service writer claims (B2.3)',
        () async {
      await setUpDb();
      final built = <_RecordingScanner>[];
      final svc = service(
        android: true,
        claimProbe: () async => false,
        standDownProbe: () async => true,
        built: built,
      );

      await svc.startInProcess();
      expect(svc.debugAppHostRunning, isTrue);

      // the stand-down watch polls — wait for the release to land
      final end = DateTime.now().add(const Duration(seconds: 5));
      var released = false;
      while (DateTime.now().isBefore(end)) {
        released = await WriterLeaseRepository.instance.read() == null;
        if (released && !svc.debugAppHostRunning) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(released, isTrue,
          reason: 'the stand-down releases the lease for the service writer');
      expect(svc.debugAppHostRunning, isFalse);
      expect(built.last.stops, 1,
          reason: 'the app scanner stopped before the service acquires');
    });

    test(
        'applyBackend with the app host swaps the scanner, keeps the lease, '
        'reports delivered', () async {
      await setUpDb();
      final built = <_RecordingScanner>[];
      final svc = service(
        android: true,
        claimProbe: () async => false,
        built: built,
      );
      await svc.startInProcess();
      final heartbeatAtAcquire =
          (await WriterLeaseRepository.instance.read())!.heartbeatMs;

      await SettingsRepository.instance
          .setChainBackend(ChainBackendKind.frigate);
      final result = await svc.applyBackend();

      expect(result, BackendApplyResult.delivered);
      expect(built.last.kind, ChainBackendKind.frigate,
          reason: 'the committed backend now occupies the slot');
      expect(built.last.stops, 0, reason: 'the NEW scanner has only started');
      expect(built.first.stops, 1, reason: 'the old scanner was stopped');
      final row = await WriterLeaseRepository.instance.read();
      expect(row!.writerId, _appId);
      expect(row.heartbeatMs, greaterThanOrEqualTo(heartbeatAtAcquire),
          reason: 'soak criterion 2: the swap must not release the lease');
    });

    test(
        'applyBackend with no host and no live service names the divergence '
        '(M-c)', () async {
      await setUpDb();
      final built = <_RecordingScanner>[];
      // non-android VM: no service, and the app host was never started
      final svc = service(android: false, built: built);

      final result = await svc.applyBackend();

      expect(result, BackendApplyResult.noService,
          reason: 'M-c: a not-delivered apply names its reason so the UI '
              'can surface the divergence instead of discarding a bool');
      expect(built, isEmpty);
    });
  });
}
