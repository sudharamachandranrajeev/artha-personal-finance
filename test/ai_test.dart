import 'dart:convert';

import 'package:artha/db/database.dart';
import 'package:artha/modules/finance/ai/ai_provider.dart';
import 'package:artha/modules/finance/ai/books_check.dart';
import 'package:artha/modules/finance/domain/accounting.dart';
import 'package:artha/modules/finance/domain/ledger.dart';
import 'package:artha/modules/finance/insights/assistant.dart';
import 'package:artha/modules/finance/reports/reports.dart';
import 'package:brahma_core/brahma_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support.dart';

void main() {
  group('providers', () {
    test('Ollama only over plain http on the user\'s own network', () {
      expect(checkOllamaUrl('http://localhost:11434').port, 11434);
      expect(checkOllamaUrl('http://100.101.1.2:11434').host, '100.101.1.2');
      expect(checkOllamaUrl('https://models.example.com').scheme, 'https');
      expect(() => checkOllamaUrl('http://models.example.com'), throwsA(isA<AssistantException>()));
      expect(() => checkOllamaUrl('localhost'), throwsA(isA<AssistantException>()));
    });

    test('Ollama sends the schema as format and reads the message', () async {
      late Map<String, Object?> sent;
      final ai = OllamaProvider(
        'http://localhost:11434',
        'llama3.1',
        client: MockClient((req) async {
          expect(req.url.path, '/api/chat');
          sent = jsonDecode(req.body) as Map<String, Object?>;
          return http.Response(
            jsonEncode({
              'message': {'content': '{"ok":true}'},
            }),
            200,
          );
        }),
      );
      expect(await ai.json(system: 's', user: 'u', schema: {'type': 'object'}), {'ok': true});
      expect(sent['format'], {'type': 'object'});
      expect(sent['stream'], false);
      expect(ai.needsApproval, isFalse);
    });

    test('a missing local model says how to install it', () async {
      final ai = OllamaProvider(
        'http://localhost:11434',
        'qwen3',
        client: MockClient((_) async => http.Response('{"error":"model not found"}', 404)),
      );
      expect(
        () => ai.json(system: 's', user: 'u', schema: {}),
        throwsA(predicate((e) => '$e'.contains('ollama pull qwen3'))),
      );
    });

    test('Claude asks for structured output and handles refusals', () async {
      late Map<String, Object?> sent;
      var reply = <String, Object?>{
        'stop_reason': 'end_turn',
        'content': [
          {'type': 'text', 'text': '{"summary":"fine","items":[]}'},
        ],
      };
      final ai = ClaudeProvider(
        'key',
        client: MockClient((req) async {
          expect(req.headers['x-api-key'], 'key');
          sent = jsonDecode(req.body) as Map<String, Object?>;
          return http.Response(jsonEncode(reply), 200);
        }),
      );
      expect((await ai.json(system: 's', user: 'u', schema: booksSchema))['summary'], 'fine');
      expect((sent['output_config'] as Map)['format'], {'type': 'json_schema', 'schema': booksSchema});
      expect(sent.containsKey('tools'), isFalse);
      expect(ai.needsApproval, isTrue);

      reply = {'stop_reason': 'refusal', 'content': []};
      expect(
        () => ai.json(system: 's', user: 'u', schema: booksSchema),
        throwsA(predicate((e) => '$e'.contains('local model'))),
      );
    });
  });

  group('books check', () {
    late AppDatabase db;
    late Ledger ledger;
    late String bank;
    setUp(() async {
      db = await openTestDatabase();
      ledger = Ledger(await Store.open(db));
      await ledger.seedDefaults('GBP');
      bank = await ledger.saveAccount(name: 'Current', subtype: 'current', commodityId: 'GBP');
      for (final (date, amount, payee) in [
        ('2026-11-01', -250000, 'Salary'),
        ('2026-11-03', 4500, 'Cafe'),
        ('2026-11-20', 12000, 'Shop'),
      ]) {
        await ledger.saveEntry(
          simpleEntry(
            date: date,
            currency: 'GBP',
            accountId: bank,
            categoryId: uncategorizedId,
            amount: amount,
            payee: payee,
          ),
        );
      }
    });
    tearDown(() => db.close());

    test('mismatches are graded by size, age and kind', () async {
      await ledger.saveBalanceCheck(bank, '2026-11-25', 233540); // 40p off
      var r = await Reports.load(db, 'GBP');
      expect((await booksFindings(r, '2026-11-29')).single.severity, Severity.info);
      expect(tallySeverity((await r.tally()).single, '2027-06-01'), Severity.info);
      await ledger.saveBalanceCheck(bank, '2026-11-25', 245500); // £120 off
      r = await Reports.load(db, 'GBP');
      final row = (await r.tally()).single;
      expect(tallySeverity(row, '2026-11-29'), Severity.problem);
      expect(tallySeverity(row, '2027-06-01'), Severity.warning);
    });

    test('clean books have no findings', () async {
      await ledger.saveBalanceCheck(bank, '2026-11-25', 233500);
      expect(await booksFindings(await Reports.load(db, 'GBP'), '2026-11-29'), isEmpty);
    });

    test('a statement mismatch becomes a finding with its ledger in the brief', () async {
      // The statement misses the £120 shop payment.
      // (simpleEntry amounts are money out of the account.)
      await ledger.saveBalanceCheck(bank, '2026-11-25', 245500);
      final r = await Reports.load(db, 'GBP');
      final findings = await booksFindings(r, '2026-11-29');
      expect(findings, hasLength(1));
      expect(findings.single.title, 'Current is £120.00 below its statement of 2026-11-25');
      expect(findings.single.accountId, bank);

      final brief = await booksBrief(r, findings, '2026-11-29');
      expect(brief.text, contains('Shop'));
      expect(brief.text, contains('Finding 0'));
      expect(brief.entryIds, hasLength(3));

      final shop = (await r.accountLedger(bank)).firstWhere((l) => l.payee == 'Shop').entryId;
      final ai = OllamaProvider(
        'http://localhost:11434',
        'llama3.1',
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'message': {
                'content': jsonEncode({
                  'summary': 'One payment differs.',
                  'items': [
                    {
                      'finding': 0,
                      'cause': 'The shop payment may be wrong.',
                      'next_step': 'Check it.',
                      'entry_ids': [shop, 'made-up-id'],
                    },
                    {'finding': 7, 'cause': 'x', 'next_step': 'y', 'entry_ids': <String>[]},
                  ],
                }),
              },
            }),
            200,
          ),
        ),
      );
      final review = await reviewBooks(ai, findings, brief);
      expect(review.items, hasLength(1));
      expect(review.items.single.entryIds, [shop]);
      expect(review.by, 'llama3.1 on localhost');
    });
  });
}
