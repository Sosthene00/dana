// t_86680077 — the backend switch teardown. When the user switches
// frigate→blindbit, _saveBlindbit stopped the frigate subscription with a
// direct app-isolate controller.stop() — which stops the RUST half only.
// The subscription lives in the foreground-service isolate (B2.1): the
// service's writer (and its phase-3 confirmation monitor's electrum leg)
// SURVIVED the switch and kept writing sync state on a blindbit backend
// (B2.3 violation) — the owner repro's graduation raced the switch exactly
// that way (logcat 2026-12-07 13:56: "frigate subscription stopped" then a
// frigate graduation 15 s later). Mirror the R11 rule already used by the
// frigate-save path (_restartFrigate): when the app isolate's controller is
// NOT the writer, ask the service to re-evaluate — it stops its writer
// gracefully (B2.8) and the fresh start() no-ops because the committed
// backend is Blindbit. Only with no live service does the in-process stop
// still run.
//
// The real ChainState is stubbed (the real updateBlindbitUrl dials the
// blindbit server); the teardown decision under test sits behind it.

import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/screens/settings/chainbackend/chain_backend_screen.dart';
import 'package:danawallet/services/frigate_subscription_controller.dart';
import 'package:danawallet/states/chain_state.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

/// Controller stub overriding only the lifecycle seams the screen touches.
class _RecordingController extends FrigateSubscriptionController {
  _RecordingController() : super(frigateState: FrigateState());

  /// R11 seam: whether this isolate's controller OWNS the subscription leg.
  /// False = a foreground service (or nobody) holds the writer.
  bool running = false;

  int stopCalls = 0;

  @override
  bool get isRunning => running;

  @override
  Future<void> stop() async {
    stopCalls++;
  }
}

/// ChainState stub: the real connect() dials the blindbit server — the
/// switch teardown decision under test sits behind it.
class _FakeChainState extends ChainState {
  @override
  Future<bool> updateBlindbitUrl(String newUrl) async => true;

  @override
  Future<bool> resetBlindbitUrl() async => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
  });

  setUp(() async {
    await SharedPreferencesAsync().clear();
  });

  /// Wallet on frigate (the repro precondition), then switch to blindbit.
  Future<(_RecordingController, int)> saveBlindbitSwitch(
      WidgetTester tester,
      {required Future<bool> Function() requestServiceRestart}) async {
    await SettingsRepository.instance
        .setChainBackend(ChainBackendKind.frigate);
    await SettingsRepository.instance.setFrigateUrl('frigate.lan:50002');

    var restartRequests = 0;
    final controller = _RecordingController();
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: MultiProvider(providers: [
      Provider<FrigateSubscriptionController>.value(value: controller),
      ChangeNotifierProvider<ChainState>.value(value: _FakeChainState()),
    ], child: ChainBackendScreen(
        probe: (url) async {},
        requestServiceRestart: () async {
          restartRequests++;
          return await requestServiceRestart();
        })))));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Blindbit'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'blindbit.example:8001');
    await tester.tap(find.text('Save backend'));
    await tester.pumpAndSettle();

    return (controller, restartRequests);
  }

  testWidgets(
      'frigate→blindbit switch with the service owning the leg: the service '
      'tears its writer down, the app isolate never stops in-process '
      '(t_86680077)', (tester) async {
    final (controller, restartRequests) = await saveBlindbitSwitch(tester,
        requestServiceRestart: () async => true);

    expect(restartRequests, 1,
        reason: 'the subscription lives in the service isolate (B2.1) — a '
            'Rust-level stop alone leaves the service writer and its '
            'confirmation monitor alive on a blindbit backend (t_86680077)');
    expect(controller.stopCalls, 0,
        reason: 'a direct in-process stop alongside the live service writer '
            'is a two-writer violation (B2.3)');
    expect(await SettingsRepository.instance.getChainBackend(),
        ChainBackendKind.blindbit,
        reason: 'the switch itself committed — the service re-evaluation '
            'must see it and not restart');
  });

  testWidgets(
      'frigate→blindbit switch with no live service: the in-process '
      'teardown still runs (t_86680077)', (tester) async {
    final (controller, restartRequests) = await saveBlindbitSwitch(tester,
        requestServiceRestart: () async => false);

    expect(restartRequests, 1,
        reason: 'the ownership probe still runs (Linux / service down '
            'returns false)');
    expect(controller.stopCalls, 1,
        reason: 'no live service: this isolate owns (or nobody owns) the '
            'leg — the direct stop is the correct teardown');
  });
}
