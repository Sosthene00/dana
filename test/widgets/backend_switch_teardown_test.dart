// t_86680077 — the backend switch teardown. When the user switches
// frigate→blindbit, the old screen stopped the frigate subscription with a
// direct app-isolate controller.stop() — which stops the RUST half only.
// The subscription lives in the foreground-service isolate (B2.1): the
// service's writer (and its phase-3 confirmation monitor's electrum leg)
// survived the switch and kept writing sync state on a blindbit backend.
//
// M-c / one-host supersedes that screen seam: the screen never stops the
// controller. It sends one applyBackend to the lease-holding host, which
// swaps scanners (and drops the pending line inside stopSubscription). A
// not-delivered apply stays on screen with the divergence message instead
// of falling back to an in-process stop.

import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/screens/settings/chainbackend/chain_backend_screen.dart';
import 'package:danawallet/services/backend_apply_result.dart';
import 'package:danawallet/services/frigate_subscription_controller.dart';
import 'package:danawallet/states/chain_state.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

/// Controller stub: the screen must not touch stop() on a backend switch.
class _RecordingController extends FrigateSubscriptionController {
  _RecordingController() : super(frigateState: FrigateState());

  int stopCalls = 0;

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
  Future<_RecordingController> saveBlindbitSwitch(
    WidgetTester tester, {
    required BackendApplyResult result,
    required void Function() onApply,
  }) async {
    await SettingsRepository.instance
        .setChainBackend(ChainBackendKind.frigate);
    await SettingsRepository.instance.setFrigateUrl('frigate.lan:50002');

    final controller = _RecordingController();
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: MultiProvider(providers: [
      Provider<FrigateSubscriptionController>.value(value: controller),
      ChangeNotifierProvider<ChainState>.value(value: _FakeChainState()),
    ], child: ChainBackendScreen(
        probe: (url) async {},
        applyBackend: () async {
          onApply();
          return result;
        })))));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Blindbit'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'blindbit.example:8001');
    await tester.tap(find.text('Save backend'));
    await tester.pumpAndSettle();

    return controller;
  }

  testWidgets(
      'frigate→blindbit switch asks the host to swap and never stops the '
      'app-isolate controller (t_86680077)', (tester) async {
    var applyCalls = 0;
    final controller = await saveBlindbitSwitch(
      tester,
      result: BackendApplyResult.delivered,
      onApply: () => applyCalls++,
    );

    expect(applyCalls, 1,
        reason: 'the subscription lives in the lease-holding host (B2.1) — '
            'a Rust-level stop alone leaves the service writer and its '
            'confirmation monitor alive on a blindbit backend (t_86680077)');
    expect(controller.stopCalls, 0,
        reason: 'a direct in-process stop alongside the live service writer '
            'is a two-writer violation (B2.3)');
    expect(await SettingsRepository.instance.getChainBackend(),
        ChainBackendKind.blindbit,
        reason: 'the switch itself committed — the host re-evaluation '
            'must see it and not restart frigate');
    expect(find.byType(ChainBackendScreen), findsNothing);
  });

  testWidgets(
      'frigate→blindbit switch with a not-delivered apply does not fall '
      'back to an in-process controller stop (t_86680077, M-c)',
      (tester) async {
    var applyCalls = 0;
    final controller = await saveBlindbitSwitch(
      tester,
      result: BackendApplyResult.noService,
      onApply: () => applyCalls++,
    );

    expect(applyCalls, 1);
    expect(controller.stopCalls, 0,
        reason: 'the screen no longer stops the controller when the host '
            'did not take the swap — that fallback was the two-writer hole');
    expect(await SettingsRepository.instance.getChainBackend(),
        ChainBackendKind.blindbit,
        reason: 'the save is committed before the apply');
    expect(find.byType(ChainBackendScreen), findsOneWidget);
    expect(find.text(backendApplyDivergenceMessage), findsOneWidget);
  });
}
