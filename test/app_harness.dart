import 'dart:io';

import 'package:artha/app/app.dart';
import 'package:artha/app/providers.dart';
import 'package:artha/app/session.dart';
import 'package:artha/modules/finance/domain/ledger.dart';
import 'package:brahma_core/brahma_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

/// The whole app over a fresh encrypted database, for widget tests.
class AppHarness {
  AppHarness(this.tester);
  final WidgetTester tester;
  late AppSession session;

  Ledger get ledger => session.ledger;

  /// Opens the database; [seed] runs before the app starts.
  Future<void> open({Future<void> Function(Ledger ledger)? seed}) async {
    await tester.runAsync(() async {
      final db = await openTestDatabase();
      final store = await Store.open(db);
      // Receipt files go to a throwaway folder, never the real app's.
      final receipts = await Directory.systemTemp.createTemp('artha-receipts');
      addTearDown(() => receipts.delete(recursive: true));
      session = AppSession(
        KeyVault(MemorySecretStore(), arthaIdentity),
        store,
        Ledger(store),
        receiptsDir: receipts,
      );
      // Past the first-run choice between this device only and sync.
      await session.db.setLocalSetting('onboarding.sync', 'done');
      // No network in tests.
      await db.setLocalSetting('fx.auto', 'off');
      await db.setLocalSetting('world.auto', 'off');
      // Nor the start-up check for a newer release on GitHub.
      await db.setLocalSetting('sentinel.updates', 'off');
      await seed?.call(session.ledger);
    });
  }

  /// [overrides] add to the standard ones, e.g. a fake AI provider.
  Future<void> run({List<Override> overrides = const []}) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...arthaOverrides(session),
          // No real device checks: on Windows they start PowerShell with a timeout timer.
          deviceFactsProvider.overrideWith((_) async => const DeviceFacts()),
          ...overrides,
        ],
        retry: (_, _) => null,
        child: const ArthaApp(),
      ),
    );
    await settle();
  }

  Future<void> close() async {
    // Disposing the scope stops the sync timers.
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => session.db.close());
  }

  /// Lets database work (real I/O) and animations finish.
  Future<void> settle() async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 400));
    }
  }

  Future<void> tap(Finder f) async {
    await tester.ensureVisible(f);
    await tester.pump();
    await tester.tap(f);
    await settle();
  }

  Future<void> tapText(String text) => tap(find.text(text).last);

  /// Types into the text field labelled [label].
  Future<void> enter(String label, String text) async {
    final f = find.widgetWithText(TextFormField, label).last;
    await tester.ensureVisible(f);
    await tester.enterText(f, text);
    await tester.pump();
  }

  /// Picks [item] from the dropdown labelled [label].
  Future<void> choose(String label, String item) async {
    await tap(find.widgetWithText(DropdownButtonFormField<String>, label).last);
    await tap(find.text(item).last);
  }

  /// Goes to a top-level page through the navigation rail (desktop sizes).
  Future<void> go(String page) =>
      tap(find.descendant(of: find.byType(NavigationRail), matching: find.text(page)));

  void desktop() {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }
}
