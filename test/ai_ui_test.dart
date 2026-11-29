import 'package:artha/modules/finance/ai/ai_provider.dart';
import 'package:artha/modules/finance/ai/suggestion_log.dart';
import 'package:artha/modules/finance/ui/ai_settings.dart' show aiProviderProvider;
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
    expect(find.text('Month end'), findsOneWidget);
    await app.tap(find.byTooltip('Back'));

    // Choosing the local model stores it for this device only.
    await app.go('Settings');
    await app.tap(find.text('Local model (Ollama)'));
    expect(await app.session.db.localSetting(aiModeSetting), 'local');

    // An address outside the user's network over plain http is refused.
    await app.tap(find.byTooltip('Set up Local model (Ollama)'));
    await tester.enterText(find.widgetWithText(TextField, 'Address'), 'http://models.example.com');
    await app.tapText('Save');
    expect(find.text('Use https:// for a model outside your own network'), findsOneWidget);
    expect(await app.session.db.localSetting(aiOllamaUrlSetting), isNull);

    await app.close();
  });

  testWidgets('an API-key provider is set up before it can be chosen; the key stays in the keychain', (
    tester,
  ) async {
    final app = AppHarness(tester)..desktop();
    await app.open(seed: seed);
    await app.run();
    await app.go('Settings');

    // Choosing OpenAI with nothing set up opens its dialog first.
    await app.tap(find.text('OpenAI'));
    expect(find.widgetWithText(AlertDialog, 'OpenAI'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'API key'), 'sk-test-0123456789');
    await tester.enterText(find.widgetWithText(TextField, 'Model'), 'gpt-test');
    await app.tapText('Save');
    expect(await app.session.db.localSetting(aiModeSetting), 'openai');
    expect(await app.session.db.localSetting(aiModelSetting(AiMode.openai)), 'gpt-test');
    expect(await app.session.keys.store.read(aiKeyName(AiMode.openai)), 'sk-test-0123456789');
    expect(find.text('gpt-test'), findsOneWidget);

    // Cancelling another provider's dialog keeps the current choice.
    await app.tap(find.text('Google Gemini'));
    await app.tapText('Cancel');
    expect(await app.session.db.localSetting(aiModeSetting), 'openai');

    await app.close();
  });

  testWidgets('AI category suggestions are applied only when chosen, and undo', (tester) async {
    late String tesco;
    final app = AppHarness(tester)..desktop();
    await app.open(
      seed: (ledger) async {
        await ledger.setUp('GBP');
        final bank = await ledger.saveAccount(name: 'Monzo', subtype: 'current', commodityId: 'GBP');
        tesco = await ledger.saveEntry(
          simpleEntry(
            date: today(),
            currency: 'GBP',
            accountId: bank,
            categoryId: uncategorizedId,
            amount: 4250,
            payee: 'TESCO STORES',
          ),
        );
        await ledger.setReviewed([tesco], reviewed: false);
      },
    );
    await app.run(
      overrides: [
        aiProviderProvider.overrideWith(
          (_) async => _FakeAi({
            'items': [
              {'entry_id': tesco, 'category_id': 'cat.groceries', 'reason': 'supermarket'},
            ],
          }),
        ),
      ],
    );

    await app.go('Transactions');
    await app.tapText('To review (1)');
    await app.tapText('Suggest with AI');
    expect(find.textContaining('Groceries'), findsOneWidget);
    await app.tapText('Apply 1');
    expect(find.text('Filed 1 entry'), findsOneWidget);
    final log = await readAiLog(app.session.db);
    expect(
      (log.first.outcome, log.first.feature, log.first.count),
      (AiOutcome.applied, 'Suggest categories', 1),
    );
    expect(find.text('All reviewed'), findsOneWidget);

    await app.tapText('Undo');
    expect(find.text('TESCO STORES'), findsWidgets);
    await app.close();
  });

  testWidgets('add from words fills the form; nothing saves until Save', (tester) async {
    late String bank;
    final app = AppHarness(tester)..desktop();
    await app.open(
      seed: (ledger) async {
        await ledger.setUp('GBP');
        bank = await ledger.saveAccount(name: 'Monzo', subtype: 'current', commodityId: 'GBP');
      },
    );
    await app.run(
      overrides: [
        aiProviderProvider.overrideWith(
          (_) async => _FakeAi({
            'kind': 'spend',
            'account_id': bank,
            'other_id': 'cat.groceries',
            'date': today(),
            'amount': '42.50',
            'payee': 'Tesco',
            'memo': '',
          }),
        ),
      ],
    );

    await app.go('Transactions');
    await app.tap(_iconButton('Add from words'));
    await tester.enterText(find.byType(TextField).last, 'paid 42.50 at tesco from monzo');
    await app.tapText('Fill the form');
    expect(find.text('New transaction'), findsOneWidget);
    expect(find.widgetWithText(TextFormField, 'Tesco'), findsOneWidget);
    expect(await tester.runAsync(() => app.ledger.db.select(app.ledger.db.entries).get()), isEmpty);

    await app.tapText('Save');
    final entries = await tester.runAsync(() => app.ledger.db.select(app.ledger.db.entries).get());
    expect(entries!.single.payee, 'Tesco');
    await app.close();
  });

  testWidgets('AI rule suggestions are added only when chosen, and undo', (tester) async {
    final app = AppHarness(tester)..desktop();
    await app.open(
      seed: (ledger) async {
        await ledger.setUp('GBP');
        final bank = await ledger.saveAccount(name: 'Monzo', subtype: 'current', commodityId: 'GBP');
        for (final n in ['2041', '3310']) {
          await ledger.saveEntry(
            simpleEntry(
              date: today(),
              currency: 'GBP',
              accountId: bank,
              categoryId: 'cat.groceries',
              amount: 1000,
              payee: 'TESCO STORES $n',
            ),
          );
        }
      },
    );
    await app.run(
      overrides: [
        aiProviderProvider.overrideWith(
          (_) async => _FakeAi({
            'items': [
              {'pattern': 'TESCO', 'category_id': 'cat.groceries', 'payee': 'Tesco', 'reason': 'supermarket'},
            ],
          }),
        ),
      ],
    );

    await app.go('Import');
    await app.tap(_iconButton('Rules'));
    await app.tap(_iconButton('Suggest rules with AI'));
    expect(find.textContaining('Matches 2 past entries'), findsOneWidget);
    await app.tapText('Add 1');
    expect(find.text('Added 1 rule'), findsOneWidget);
    expect(find.text('“TESCO”'), findsOneWidget);

    await app.tapText('Undo');
    expect(find.text('No rules yet'), findsOneWidget);
    await app.close();
  });
}

/// Hint tooltips add text after the label, so match the start.
Finder _iconButton(String label) =>
    find.byWidgetPredicate((w) => w is IconButton && (w.tooltip ?? '').startsWith(label));

class _FakeAi implements AiProvider {
  _FakeAi(this.answer);
  final Map<String, Object?> answer;
  @override
  String get label => 'Test model';
  @override
  bool get needsApproval => false;
  @override
  String get sendNote => 'It stays here.';
  @override
  Future<Map<String, Object?>> json({
    required String system,
    required String user,
    required Map<String, Object?> schema,
  }) async => answer;
}
