// t_86680077 — pending amount persists on the main screen after a
// frigate→blindbit switch + confirmation (B4.2 not honored across the
// backend switch). The B4.1 unconfirmed line is the IN-MEMORY
// FrigateState.pendingBalanceSat, backed by the frigate_candidates
// registry rows. The backend-switch teardown
// (FrigateSubscriptionController.stop) tore down the subscription but
// never dropped the pending claims: no frigate event can clear them
// anymore (the subscription is gone), the blindbit path never touches
// the B4.1 line, and the pending balance ghosts on the main screen
// until the next app restart (owner-device repro, 2026-12-07: the
// confirmed amount was added, the pending line never cleared).
//
// Pinned here against the REAL stop() teardown:
//   1. seeded pending candidates -> stop() drops them from the registry
//      (B3.5 eviction semantics — a re-subscribe re-delivers the mempool
//      snapshot and re-pends them via the B3.4 upsert);
//   2. the local FrigateState re-reads the dropped registry -> the B4.1
//      line clears (pendingBalanceSat null);
//   3. the B2.2 ping still fires so the main isolate re-reads too (the
//      service isolate owns the subscription in production, B2.1);
//   4. the t_e1a23b52 guard pattern: a late service snapshot carries no
//      pending leg and the receiver re-read hits the dropped registry —
//      the line cannot re-seed.

import 'dart:typed_data';

import 'package:danawallet/generated/rust/frb_generated.dart';
import 'package:danawallet/repositories/frigate_candidates_repository.dart';
import 'package:danawallet/services/frigate_subscription_controller.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'frigate_event_handler_test.dart' show applyMigrations;

/// Recording flutter_rust_bridge api mock: serves the one call the
/// teardown makes (stopFrigateSubscription); anything else is a bug.
class _TeardownRustApi implements RustLibApi {
  int frigateStopCalls = 0;

  @override
  Future<void> crateApiWalletFrigateStopFrigateSubscription() async {
    frigateStopCalls++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

const _txid =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

FrigateCandidate candidate({
  String txid = _txid,
  int vout = 0,
  int amountSat = 500000,
}) {
  return FrigateCandidate(
    txid: txid,
    vout: vout,
    tweak: Uint8List.fromList(List.filled(32, 7)),
    script: Uint8List.fromList([0x51, 0x20, 0xaa]),
    amountSat: amountSat,
    firstSeen: 1000,
    source: 'frigate-mempool',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  final api = _TeardownRustApi();

  setUpAll(() {
    RustLib.initMock(api: api);
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
  });

  late Database db;
  late FrigateCandidatesRepository repo;
  late FrigateState frigateState;

  setUp(() async {
    db = await databaseFactory.openDatabase(inMemoryDatabasePath);
    await applyMigrations(db);
    FrigateCandidatesRepository.testDatabaseOverride = () async => db;
    repo = FrigateCandidatesRepository.instance;
    frigateState = FrigateState();
    api.frigateStopCalls = 0;
  });

  tearDown(() async {
    await db.close();
    FrigateCandidatesRepository.testDatabaseOverride = null;
  });

  test('stop() drops the pending claims, clears the B4.1 line and fires '
      'the B2.2 ping (t_86680077)', () async {
    await repo.upsertCandidate(candidate());
    await repo.upsertCandidate(candidate(vout: 1, amountSat: 123456));
    await frigateState.refresh();
    expect(frigateState.pendingBalanceSat, 623456,
        reason: 'precondition: the B4.1 line renders the seeded pending set');

    var pings = 0;
    final controller = FrigateSubscriptionController(
      frigateState: frigateState,
      onEventProcessed: () => pings++,
    );

    await controller.stop();

    expect(await repo.getPendingCandidates(), isEmpty,
        reason: 'leaving the frigate path drops its unconfirmed claims '
            '(B3.5 semantics; a re-subscribe re-pends them, B3.4 upsert)');
    expect(frigateState.pendingBalanceSat, isNull,
        reason: 'the B4.1 line must clear on the switch teardown — no '
            'frigate event can clear it anymore, the blindbit path never '
            'touches it');
    expect(pings, 1,
        reason: 'the B2.2 ping must fire so the main isolate re-reads the '
            'dropped registry (the subscription lives in the service, B2.1)');
    expect(api.frigateStopCalls, 1,
        reason: 'the Rust-held subscription is still torn down');
  });

  test('a late service snapshot cannot re-seed the cleared line '
      '(t_e1a23b52 guard pattern, t_86680077)', () async {
    await repo.upsertCandidate(candidate());
    await frigateState.refresh();
    expect(frigateState.pendingBalanceSat, 500000);

    final controller = FrigateSubscriptionController(
      frigateState: frigateState,
    );
    await controller.stop();
    expect(frigateState.pendingBalanceSat, isNull);

    // A late in-flight service ping (snapshot + registry re-read) after the
    // teardown: the snapshot carries no pending leg (t_e1a23b52) and the
    // re-read hits the dropped registry — the line must stay cleared.
    frigateState
      ..applySnapshot(const {
        'frigateBarVisible': false,
        'frigateBarProgress': null,
        'frigateUnreachable': false,
        'frigateWarningPending': false,
      })
      ..catchUpBarVisible = true;
    await frigateState.refresh();

    expect(frigateState.pendingBalanceSat, isNull,
        reason: 'a stale snapshot must not re-seed the pending line');
  });
}
