// B1.7 one-host core (t_d6c43d2f): SyncHost lease lifecycle.
//
// These pin the seams the CORE card changes; the full one-host battery port
// (sync_host_test.dart +590 at one_host 63623c75) is the TESTS card. What is
// pinned here:
//   1. start() acquires the writer lease and starts exactly the committed
//      scanner (one scan slot, B1.7);
//   2. start() stays read-only (no scanner, lease untouched) when a live
//      foreign writer holds the lease (B2.3);
//   3. applyBackend() swaps scanners WITHOUT releasing the lease (soak
//      criterion 2: a settings save must not release the writer lease);
//   4. a drain that outlives drainTimeout FAILS the swap (M-a): the slot is
//      left empty, the lease stays held, no second writer is ever started
//      over a possibly-still-writing scan;
//   5. stop() is the only path that releases the lease (B2.8);
//   6. the app-host stand-down: the service writer's claim stops the
//      scanner and releases the lease so the service's acquisition retry
//      succeeds (B2.3 handoff);
//   7. the retry policy: blocked acquisitions retry with backoff per
//      LeaseAcquirePolicy and onAcquireBlocked sees every attempt.
//
// ignore_for_file: unimplemented_noSuchMethod
import 'dart:async';
import 'dart:io';

import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/repositories/writer_lease_repository.dart';
import 'package:danawallet/services/sync_host.dart';
import 'package:danawallet/services/writer_lease.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'writer_lease_test.dart' as lease_helpers
    show cleanupTempDirs, openTestDb;

const _serviceId = WriterLease.serviceWriterId;
const _appId = WriterLease.appWriterId;

/// Recording SyncScanner fake: counts lifecycle calls and can park stop()
/// (the drain) on a completer to simulate an in-flight scan Rust refuses to
/// interrupt.
class _RecordingScanner implements SyncScanner {
  _RecordingScanner(this.scannerKind);

  final ChainBackendKind scannerKind;
  int starts = 0;
  int wakes = 0;
  int stops = 0;

  /// When set and not completed, stop() blocks on it (a drain in flight).
  Completer<void>? stopGate;

  @override
  ChainBackendKind get kind => scannerKind;

  @override
  Future<void> start() async {
    starts++;
  }

  @override
  Future<void> stop({bool drain = true}) async {
    stops++;
    final gate = stopGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
  }

  @override
  Future<void> wake() async {
    wakes++;
  }
}

/// The scanners a host built, in build order (last = current occupant).
typedef _BuiltScanners = List<_RecordingScanner>;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // the lease rows land in an ffi sqlite file DB (see writer_lease_test);
  // the global sqflite factory must point at ffi for any code path that
  // reaches DatabaseHelper (sqfliteFfiInit alone does NOT set it)
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  tearDownAll(lease_helpers.cleanupTempDirs);

  group('SyncHost (B1.7 one writer, one scanner)', () {
    Database? db;
    Directory? tmpDir;
    // deterministic clock, advanced explicitly by the tests
    int clockMs = 1700000000000;

    setUp(() async {
      clockMs = 1700000000000;
      db = null;
      tmpDir = null;
      // the committed backend the host reads in _occupy
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.withData(const {});
      await SettingsRepository.instance
          .setChainBackend(ChainBackendKind.blindbit);
    });

    Future<void> setUpDb() async {
      tmpDir = await Directory.systemTemp.createTemp('b17-host-');
      db = await lease_helpers.openTestDb();
      WriterLeaseRepository.testDatabaseOverride = () async => db!;
    }

    Future<void> seedForeignLiveLease() async {
      await WriterLeaseRepository.instance
          .write(_serviceId, clockMs - 1000); // fresh heartbeat 1 s ago
    }

    Future<(SyncHost, _BuiltScanners)> makeHost({
      WriterLease? lease,
      LeaseAcquirePolicy? acquirePolicy,
      Future<void> Function(int attempt)? onAcquireBlocked,
      Future<bool> Function()? standDownProbe,
      void Function()? onStandDown,
      Duration standDownInterval = const Duration(seconds: 5),
      Duration drainTimeout = const Duration(seconds: 10),
    }) async {
      final built = <_RecordingScanner>[];
      final host = SyncHost(
        lease: lease ??
            WriterLease(
              writerId: _appId,
              nowMillis: () => clockMs,
            ),
        buildScanner: (kind, _) {
          final scanner = _RecordingScanner(kind);
          built.add(scanner);
          return scanner;
        },
        acquirePolicy: acquirePolicy,
        onAcquireBlocked: onAcquireBlocked,
        standDownProbe: standDownProbe,
        onStandDown: onStandDown,
        standDownInterval: standDownInterval,
        drainTimeout: drainTimeout,
      );
      return (host, built);
    }

    tearDown(() async {
      WriterLeaseRepository.testDatabaseOverride = null;
      await db?.close();
      if (tmpDir != null) {
        await tmpDir!.delete(recursive: true);
      }
    });

    test('start acquires the lease and starts exactly the committed scanner',
        () async {
      await setUpDb();

      final (host, built) = await makeHost();
      expect(await host.start(), isTrue);
      expect(host.isRunning, isTrue);
      expect(host.scanner, isNotNull);
      expect(host.scanner!.kind, ChainBackendKind.blindbit);
      expect(built, hasLength(1));
      expect(built.last.starts, 1);

      final row = await WriterLeaseRepository.instance.read();
      expect(row!.writerId, _appId,
          reason: 'the host holds the writer lease while it runs');
    });

    test('a live foreign writer holds the lease — start starts no scanner',
        () async {
      await setUpDb();
      await seedForeignLiveLease();

      final (host, built) = await makeHost();
      expect(await host.start(), isFalse,
          reason: 'B2.3: one-shot acquisition without a policy stays '
              'read-only when a live writer holds the lease');
      expect(host.isRunning, isFalse);
      expect(host.scanner, isNull);
      expect(built, isEmpty,
          reason: 'no scanner is ever built without the lease');

      final row = await WriterLeaseRepository.instance.read();
      expect(row!.writerId, _serviceId,
          reason: 'the foreign lease must not be overwritten');
    });

    test(
        'applyBackend swaps scanners WITHOUT releasing the lease '
        '(soak criterion 2)', () async {
      await setUpDb();

      final (host, built) = await makeHost();
      expect(await host.start(), isTrue);
      final heartbeatAtAcquire =
          (await WriterLeaseRepository.instance.read())!.heartbeatMs;

      // the user saved a different backend
      await SettingsRepository.instance
          .setChainBackend(ChainBackendKind.frigate);
      await host.applyBackend();

      expect(built.first.stops, 1, reason: 'the occupant was stopped');
      expect(built.last.kind, ChainBackendKind.frigate,
          reason: 'the committed backend now occupies the slot');
      final row = await WriterLeaseRepository.instance.read();
      expect(row!.writerId, _appId,
          reason: 'the swap must hold the lease across the swap (B1.7)');
      expect(row.heartbeatMs, greaterThanOrEqualTo(heartbeatAtAcquire));
    });

    test('a drain that outlives drainTimeout FAILS the swap (M-a)', () async {
      await setUpDb();

      final (host, built) =
          await makeHost(drainTimeout: const Duration(milliseconds: 50));
      expect(await host.start(), isTrue);
      // park the drain: the scan never honours the interrupt
      built.last.stopGate = Completer<void>();

      await expectLater(
        host.applyBackend(),
        throwsA(isA<SyncDrainTimeoutException>()),
        reason: 'M-a: a timed-out drain is a FAILED swap, never a proceed — '
            'the host must not start another writer over a scan that may '
            'still be writing',
      );
      expect(host.scanner, isNull,
          reason: 'empty-slot policy: no scanner runs after a failed swap');
      final row = await WriterLeaseRepository.instance.read();
      expect(row!.writerId, _appId,
          reason: 'the lease stays held after a failed swap');

      // unblock the parked drain so nothing dangles past the test
      built.last.stopGate!.complete();
    });

    test('stop is the only path that releases the lease', () async {
      await setUpDb();

      final (host, _) = await makeHost();
      expect(await host.start(), isTrue);
      await host.stop();

      expect(host.isRunning, isFalse);
      expect(await WriterLeaseRepository.instance.read(), isNull,
          reason: 'B2.8: graceful stop clears the lease so the next writer '
              'proceeds immediately');
    });

    test('the app host stands down when the service writer claims (B2.3)',
        () async {
      await setUpDb();

      var stoodDown = false;
      final (host, built) = await makeHost(
        standDownProbe: () async => true,
        onStandDown: () => stoodDown = true,
        standDownInterval: const Duration(milliseconds: 10),
      );
      expect(await host.start(), isTrue);

      // onStandDown fires AFTER stop() completes (lease released) — poll for
      // the callback, not for host.stoodDown (set before the stop awaits)
      final end = DateTime.now().add(const Duration(seconds: 5));
      while (!stoodDown && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(host.stoodDown, isTrue, reason: 'the service claim was observed');
      expect(stoodDown, isTrue);
      expect(host.isRunning, isFalse);
      expect(built.last.stops, 1,
          reason: 'the app scanner stopped so the service acquisition '
              'retry succeeds (B2.3 handoff)');
      expect(await WriterLeaseRepository.instance.read(), isNull,
          reason: 'the lease was released for the service writer');
    });

    test('the retry policy re-attempts a blocked acquisition with backoff',
        () async {
      await setUpDb();
      await seedForeignLiveLease();

      final attempts = <int>[];
      final (host, _) = await makeHost(
        acquirePolicy: const LeaseAcquirePolicy(
          maxAttempts: 3,
          initialDelay: Duration(milliseconds: 1),
          backoffMultiplier: 2,
          maxDelay: Duration(milliseconds: 5),
        ),
        onAcquireBlocked: (attempt) async {
          attempts.add(attempt);
        },
      );

      expect(await host.start(), isFalse,
          reason: 'the retry budget is exhausted against a live writer');
      expect(attempts, [1, 2, 3],
          reason: 'onAcquireBlocked fires after every blocked attempt — the '
              'service host uses it to mark its liveness');
    });
  });
}
