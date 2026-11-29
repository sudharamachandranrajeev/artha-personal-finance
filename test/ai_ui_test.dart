import 'package:artha/modules/finance/ai/ai_provider.dart';
import 'package:artha/modules/finance/domain/accounting.dart';
import 'package:artha/modules/finance/domain/ledger.dart';
import 'package:brahma_core/brahma_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_harness.dart';

void main() {
  Future<void> seed(Ledger ledger) async {
    await ledger.setUp('GBP');
    final bank = await ledger.saveAccount(name: 'Monzo', subtype: 'current', commodityId: 'GBP');
    await ledger.saveEntry(
      simpleEntry(
        date: addDays(today(), -3),
        currency: 'GBP',
        accountId: bank,
        categoryId: otherIncomeId,
        amount: -100000,
      ),
    );
    // The statement says £1,120: the ledger is £120 short.
    await ledger.saveBalanceCheck(bank, addDays(today(), -1), 112000);
  }

  testWidgets('a statement mismatch leads to the books check; AI stays off until chosen', (tester) async {
    final app = AppHarness(tester)..desktop();
    await app.open(seed: seed);
    await app.run();

    await app.tapText('Check my books');
    expect(find.text('Monzo is £120.00 below its statement of ${addDays(today(), -1)}'), findsOneWidget);
    expect(find.text('AI help is off'), findsOneWidget);
    await app.tap(find.byTooltip('Back'));

    // Choosing the local model stores it for this device only.
    await app.go('Settings');
    await app.tap(find.text('Local model (Ollama)'));
    expect(await app.session.db.localSetting(aiModeSetting), 'local');

    // An address outside the user's network over plain http is refused.
    await app.tap(find.byTooltip('Change model'));
    await tester.enterText(find.widgetWithText(TextField, 'Address'), 'http://models.example.com');
    await app.tapText('Save');
    expect(find.text('Use https:// for a model outside your own network'), findsOneWidget);
    expect(await app.session.db.localSetting(aiOllamaUrlSetting), isNull);

    await app.close();
  });
}
