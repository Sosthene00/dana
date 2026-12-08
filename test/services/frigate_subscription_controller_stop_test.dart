// Frigate scanner stop leg (t_197eac90) — the backend-swap drain.
//
// The soak at 4ea91c9a (t_29a4b0f8 fixture) showed a frigate→blindbit save
// whose drain hung past the host's 10 s bound: stopSubscription() awaited
// the confirmation monitor's electrum teardown BEFORE stopping the
// Rust-held subscription, so a wedged electrum close stalled the whole
// swap (M-a: swap failed, slot left empty), and the stale stop leg it
// eventually fired killed the newborn subscription of the NEXT swap 3 ms
// after it started (zombie: "looks alive, holds no subscription").
//
// Contract pinned here (recording RustLib mock + a monitor whose stop()
// never returns):
//   1. stopSubscription() stops the Rust-held subscription FIRST and
//      completes promptly even when the monitor's stop never returns —
//      a wedged electrum close may never again stall a backend swap;
//   2. an epoch-owning controller stops through stopIfEpoch with ITS epoch
//      and never falls back to the unconditional stop (a stale leg must be
//      a logged no-op, not a kill — t_f676e7eb semantics);
//   3. a controller that never captured an epoch keeps the legacy
//      unconditional stop.
//
// ignore_for_file: unimplemented_noSuchMethod

import 'dart:async';

import 'package:danawallet/generated/rust/frb_generated.dart';
import 'package:danawallet/services/frigate_confirmation_monitor.dart';
import 'package:danawallet/services/frigate_subscription_controller.dart';
import 'package:danawallet/services/frigate_warning_gate.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart';

class _RecordingRustApi implements RustLibApi {
  /// Call-order trace across both seams (Rust stop legs and the monitor).
  final List<String> trace = [];
  int unconditionalStops = 0;
  final List<int> epochStops = [];

  /// Epochs for which the guarded stop reports "not the held instance"
  /// (stale teardown leg — the Rust guard's no-op path).
  final Set<int> staleEpochs = {};

  @override
  Future<void> crateApiWalletFrigateStopFrigateSubscription() async {
    unconditionalStops++;
    trace.add('rust-unconditional-stop');
  }

  @override
  Future<bool> crateApiWalletFrigateStopFrigateSubscriptionIfEpoch(
      {required int epoch}) async {
    epochStops.add(epoch);
    trace.add('rust-epoch-stop:$epoch');
    return !staleEpochs.contains(epoch);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Monitor whose stop() never completes — the wedged electrum close the
/// device showed during the failed frigate→blindbit swap.
class _HangingMonitor implements FrigateConfirmationMonitor {
  bool stopCalled = false;

  @override
  Future<void> stop() async {
    stopCalled = true;
    await Completer<void>().future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final api = _RecordingRustApi();

  setUpAll(() {
    RustLib.initMock(api: api);
    Logger.level = Level.off;
  });

  setUp(() {
    api.trace.clear();
    api.unconditionalStops = 0;
    api.epochStops.clear();
    api.staleEpochs.clear();
  });

  test('stop leg: Rust subscription stops FIRST and the swap drain '
      'completes despite a wedged monitor stop (t_197eac90)', () async {
    final controller = FrigateSubscriptionController(
      frigateState: FrigateState(),
      confirmationMonitor: _HangingMonitor(),
      warningGate: FrigateWarningGate(
        getUrl: () async => null,
        isPublic: () async => false,
        isAcked: () async => true,
      ),
      stopLegTimeout: const Duration(milliseconds: 100),
    );

    await controller.stopSubscription().timeout(const Duration(seconds: 5));

    expect(api.unconditionalStops, 1,
        reason: 'the Rust-held subscription must be stopped by the stop leg '
            'itself, not left hanging behind the monitor teardown');
    expect(api.trace.first, 'rust-unconditional-stop',
        reason: 'the Rust stop must come BEFORE the monitor teardown so a '
            'wedged electrum close can never stall the swap');
  });

  test('epoch-owning controller stops through the guarded teardown and '
      'never falls back to the unconditional stop (t_f676e7eb)', () async {
    final controller = FrigateSubscriptionController(
      frigateState: FrigateState(),
      confirmationMonitor: _HangingMonitor(),
      warningGate: FrigateWarningGate(
        getUrl: () async => null,
        isPublic: () async => false,
        isAcked: () async => true,
      ),
      stopLegTimeout: const Duration(milliseconds: 100),
    );
    controller.ownedEpochForTest = 42;

    await controller.stopSubscription().timeout(const Duration(seconds: 5));

    expect(api.epochStops, [42]);
    expect(api.unconditionalStops, 0,
        reason: 'an epoch-owning controller must never use the unconditional '
            'stop — it does not own a subscription it cannot name');
  });

  test('a stale teardown leg (guard says not-held) is a no-op, never a '
      'fallback kill (t_f676e7eb)', () async {
    final controller = FrigateSubscriptionController(
      frigateState: FrigateState(),
      confirmationMonitor: _HangingMonitor(),
      warningGate: FrigateWarningGate(
        getUrl: () async => null,
        isPublic: () async => false,
        isAcked: () async => true,
      ),
      stopLegTimeout: const Duration(milliseconds: 100),
    );
    controller.ownedEpochForTest = 42;
    api.staleEpochs.add(42);

    await controller.stopSubscription().timeout(const Duration(seconds: 5));

    expect(api.epochStops, [42]);
    expect(api.unconditionalStops, 0,
        reason: 'a stale leg must be a logged no-op — falling back to the '
            'unconditional stop would kill the newborn subscription');
  });

  test('an epoch-less controller keeps the legacy unconditional stop',
      () async {
    final controller = FrigateSubscriptionController(
      frigateState: FrigateState(),
      confirmationMonitor: _HangingMonitor(),
      warningGate: FrigateWarningGate(
        getUrl: () async => null,
        isPublic: () async => false,
        isAcked: () async => true,
      ),
      stopLegTimeout: const Duration(milliseconds: 100),
    );

    await controller.stopSubscription().timeout(const Duration(seconds: 5));

    expect(api.unconditionalStops, 1);
    expect(api.epochStops, isEmpty);
  });
}
