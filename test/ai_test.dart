import 'dart:convert';
import 'dart:io';

import 'package:artha/db/database.dart';
import 'package:artha/modules/finance/ai/ai_provider.dart';
import 'package:artha/modules/finance/ai/books_check.dart';
import 'package:artha/modules/finance/ai/categorise.dart';
import 'package:artha/modules/finance/ai/cli_provider.dart';
import 'package:artha/modules/finance/ai/suggestion_log.dart';
import 'package:artha/modules/finance/ai/csv_map.dart';
import 'package:artha/modules/finance/ai/draft_entry.dart';
import 'package:artha/modules/finance/ai/rule_suggest.dart';
import 'package:artha/modules/finance/domain/accounting.dart';
import 'package:artha/modules/finance/domain/ledger.dart';
import 'package:artha/modules/finance/insights/assistant.dart';
import 'package:artha/modules/finance/reports/reports.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:brahma_core/brahma_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support.dart';

void main() {
  group('providers', () {
    test('Ollama only over plain http on the user\'s own network', () {
      expect(checkOllamaUrl('http://localhost:11434').port, 11434);
      expect(checkOllamaUrl('http://100.64.0.1:11434').host, '100.64.0.1');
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
        throwsA(predicate((e) => '$e'.contains('another provider'))),
      );
    });
  });

  group('OpenAI-format services', () {
    http.Response chat(String content, {String finish = 'stop'}) => http.Response(
      jsonEncode({
        'choices': [
          {
            'finish_reason': finish,
            'message': {'role': 'assistant', 'content': content},
          },
        ],
      }),
      200,
    );

    test('strict schema first, key as a bearer token, fenced JSON accepted', () async {
      late http.Request seen;
      final ai = OpenAiCompatibleProvider(
        title: 'OpenAI',
        baseUrl: 'https://api.openai.com/v1/',
        model: 'some-model',
        apiKey: 'sk-test',
        client: MockClient((req) async {
          seen = req;
          return chat('```json\n{"ok":true}\n```');
        }),
      );
      expect(await ai.json(system: 's', user: 'u', schema: categoriseSchema), {'ok': true});
      expect(seen.url.toString(), 'https://api.openai.com/v1/chat/completions');
      expect(seen.headers['authorization'], 'Bearer sk-test');
      final body = jsonDecode(seen.body) as Map<String, Object?>;
      expect(body['model'], 'some-model');
      expect(body['response_format'], {
        'type': 'json_schema',
        'json_schema': {'name': 'answer', 'strict': true, 'schema': categoriseSchema},
      });
      expect((ai.needsApproval, ai.label), (true, 'OpenAI (some-model)'));
      expect(ai.sendNote, contains('billed to your OpenAI account'));
    });

    test('a service without schema support gets JSON mode, then plain text', () async {
      final formats = <Object?>[];
      final systems = <String>[];
      final ai = OpenAiCompatibleProvider(
        title: 'Custom service',
        baseUrl: 'http://localhost:1234/v1',
        model: 'local-model',
        client: MockClient((req) async {
          final body = jsonDecode(req.body) as Map<String, Object?>;
          formats.add((body['response_format'] as Map?)?['type']);
          systems.add(((body['messages'] as List).first as Map)['content'] as String);
          expect(req.headers.containsKey('authorization'), isFalse);
          return formats.length < 3
              ? http.Response('{"error":{"message":"bad format"}}', 400)
              : chat('{"ok":1}');
        }),
      );
      expect(await ai.json(system: 'sys', user: 'u', schema: {'type': 'object'}), {'ok': 1});
      expect(formats, ['json_schema', 'json_object', null]);
      expect(systems.first, 'sys');
      expect(systems.last, contains(schemaInstruction));
      // On the user's own network nothing needs approving.
      expect(ai.needsApproval, isFalse);
    });

    test('plain errors for a wrong model, refusals and cut-off answers', () async {
      var reply = http.Response('{"error":{"message":"no such model"}}', 404);
      final ai = OpenAiCompatibleProvider(
        title: 'OpenRouter',
        baseUrl: OpenAiService.openrouter.baseUrl,
        model: 'x/y',
        apiKey: 'k',
        client: MockClient((_) async => reply),
      );
      Future<Object?> err() =>
          ai.json(system: 's', user: 'u', schema: {}).then<Object?>((_) => null, onError: (Object e) => e);
      expect('${await err()}', contains('OpenRouter has no model "x/y"'));
      reply = http.Response(
        jsonEncode({
          'choices': [
            {
              'message': {'refusal': 'no', 'content': null},
            },
          ],
        }),
        200,
      );
      expect('${await err()}', contains('declined'));
      reply = chat('{"a":', finish: 'length');
      expect('${await err()}', contains('too long'));
    });

    test('model lists and address rules', () async {
      final ai = OpenAiCompatibleProvider(
        title: 'Google Gemini',
        baseUrl: OpenAiService.gemini.baseUrl,
        model: '',
        apiKey: 'k',
        client: MockClient((req) async {
          expect(req.url.path, '/v1beta/openai/models');
          return http.Response('{"data":[{"id":"b"},{"id":"a"}]}', 200);
        }),
      );
      expect(await ai.models(), ['a', 'b']);
      expect(
        () => OpenAiCompatibleProvider(title: 'C', baseUrl: 'http://api.example.com/v1', model: 'm'),
        throwsA(isA<AssistantException>()),
      );
    });
  });

  group('subscription tools', () {
    late List<String> args;
    late String input;
    late String dir;
    CliRunner runner(CliResult Function(List<String> args) reply) => (exe, a, i, d, _) async {
      args = a;
      input = i;
      dir = d;
      return reply(a);
    };

    test('Claude Code runs with no tools and returns the checked answer', () async {
      final ai = CliProvider(
        CliTool.claudeCode,
        locate: (_) => 'claude-bin',
        runner: runner(
          (_) => (
            exitCode: 0,
            stdout: jsonEncode({
              'type': 'result',
              'is_error': false,
              'result': '{"ok":true}',
              'structured_output': {'ok': true},
            }),
            stderr: '',
          ),
        ),
      );
      expect(await ai.json(system: 'sys', user: 'data', schema: {'type': 'object'}), {'ok': true});
      expect(args.sublist(0, 3), ['-p', '--output-format', 'json']);
      expect(args[args.indexOf('--tools') + 1], '');
      expect(args, containsAll(['--restricted', '--strict-mcp-config', '--no-session-persistence']));
      expect(args[args.indexOf('--json-schema') + 1], '{"type":"object"}');
      expect(input, 'data');
      // An empty working folder, removed afterwards.
      expect(Directory(dir).existsSync(), isFalse);
      expect(ai.needsApproval, isTrue);
      expect(ai.sendNote, contains('your Claude plan'));
    });

    test('not signed in, not installed', () async {
      final ai = CliProvider(
        CliTool.claudeCode,
        locate: (_) => 'claude-bin',
        runner: runner(
          (_) => (
            exitCode: 1,
            stdout: jsonEncode({
              'type': 'result',
              'is_error': true,
              'result': 'Not logged in · Please run /login',
            }),
            stderr: '',
          ),
        ),
      );
      expect(
        () => ai.json(system: 's', user: 'u', schema: {}),
        throwsA(predicate((e) => '$e'.contains('not signed in'))),
      );
      final missing = CliProvider(CliTool.antigravity, locate: (_) => null);
      expect(
        () => missing.json(system: 's', user: 'u', schema: {}),
        throwsA(predicate((e) => '$e'.contains('Antigravity is not installed'))),
      );
    });

    test('Codex runs read-only in an empty folder and writes its answer to a file', () async {
      final ai = CliProvider(
        CliTool.codex,
        model: 'm1',
        locate: (_) => 'codex-bin',
        runner: runner((a) {
          expect(Directory(a[a.indexOf('-C') + 1]).listSync(), isEmpty);
          expect(File(a[a.indexOf('--output-schema') + 1]).readAsStringSync(), '{"type":"object"}');
          File(a[a.indexOf('-o') + 1]).writeAsStringSync('{"ok":2}');
          return (exitCode: 0, stdout: '', stderr: '');
        }),
      );
      expect(await ai.json(system: 'sys', user: 'data', schema: {'type': 'object'}), {'ok': 2});
      expect(args.first, 'exec');
      expect(args[args.indexOf('--sandbox') + 1], 'read-only');
      expect(args, containsAll(['--ephemeral', '--ignore-user-config', 'browser_use', '-m', 'm1']));
      expect(args.last, '-');
      expect(input, startsWith('sys'));
      expect(input, endsWith('data'));
    });

    test('Antigravity gets the text as a stream-json message in plan mode', () async {
      final ai = CliProvider(
        CliTool.antigravity,
        locate: (_) => 'agy-bin',
        runner: runner((a) {
          expect(File(a[a.indexOf('--json-schema') + 1]).readAsStringSync(), '{"type":"object"}');
          expect(Directory(a[a.indexOf('--add-dir') + 1]).listSync(), isEmpty);
          return (
            exitCode: 0,
            stdout: [
              jsonEncode({'event': 'init', 'cwd': 'x'}),
              jsonEncode({
                'event': 'result',
                'result': {
                  'status': 'SUCCESS',
                  'response': '{"ok":3}',
                  'structured_output': {'ok': 3},
                },
              }),
            ].join('\n'),
            stderr: '',
          );
        }),
      );
      expect(await ai.json(system: 'sys', user: 'data', schema: {'type': 'object'}), {'ok': 3});
      expect(args[args.indexOf('--mode') + 1], 'plan');
      expect(args[args.indexOf('--input-format') + 1], 'stream-json');
      expect(args, isNot(contains('-p')));
      final message = jsonDecode(input) as Map<String, Object?>;
      expect(message['event'], 'user');
      expect(((message['message'] as Map)['content'] as String), allOf(startsWith('sys'), endsWith('data')));

      final signedOut = CliProvider(
        CliTool.antigravity,
        locate: (_) => 'agy-bin',
        runner: runner(
          (_) => (
            exitCode: 1,
            stdout: jsonEncode({'status': 'ERROR', 'response': '', 'error': 'authentication required'}),
            stderr: '',
          ),
        ),
      );
      expect(
        () => signedOut.json(system: 's', user: 'u', schema: {}),
        throwsA(predicate((e) => '$e'.contains('Antigravity is not signed in'))),
      );
      expect(parseAiMode('geminiCli'), AiMode.antigravity);
    });
  });

  group('suggestion log', () {
    test('every ask is logged with counts only, newest first, capped', () async {
      final db = await openTestDatabase();
      var fail = false;
      final ai = LoggedAiProvider(
        _ScriptedAi((system) {
          if (fail) throw AssistantException('offline');
          return {
            'items': [1, 2, 3],
          };
        }),
        db,
      );
      await ai.json(system: categoriseSystem, user: 'TESCO 42.50 secret memo', schema: {});
      fail = true;
      await expectLater(
        ai.json(system: ruleSystem, user: 'u', schema: {}),
        throwsA(isA<AssistantException>()),
      );
      var log = await readAiLog(db);
      expect(
        [for (final e in log) (e.feature, e.outcome, e.count)],
        [('Suggest rules', AiOutcome.failed, 0), ('Suggest categories', AiOutcome.answered, 3)],
      );
      expect(log.first.note, contains('offline'));
      // The text sent is never stored.
      expect(await db.localSetting(aiLogSetting), isNot(contains('TESCO')));

      for (var i = 0; i < aiLogLimit + 5; i++) {
        await addAiLog(
          db,
          AiLogEntry(at: DateTime(2026), feature: 'f$i', provider: 'p', outcome: AiOutcome.applied),
        );
      }
      log = await readAiLog(db);
      expect((log.length, log.first.feature), (aiLogLimit, 'f${aiLogLimit + 4}'));
      await clearAiLog(db);
      expect(await readAiLog(db), isEmpty);
      await db.close();
    });
  });

  group('gap hints', () {
    LedgerLine line(String id, String date, String payee, int amount) => LedgerLine(
      entryId: id,
      date: date,
      payee: payee,
      memo: '',
      status: 'cleared',
      counterparts: const [],
      amount: amount,
      balance: 0,
    );

    test('an entry the size of the gap, a double entry, a late date', () {
      final lines = [
        line('a', '2026-11-02', 'Gym', -3000),
        line('b', '2026-11-03', 'gym', -3000),
        line('c', '2026-11-10', 'Shop', -12000),
        line('d', '2026-11-27', 'Rent', -50000),
      ];
      // Ledger £120 below the statement: the shop payment may not be on it.
      expect(gapHints(lines, '2026-11-25', -12000, 'GBP').map((h) => h.entryIds), [
        ['c'],
        ['a', 'b'],
      ]);
      // Ledger £500 above: the bank counted the rent before the 25th.
      final late = gapHints(lines, '2026-11-25', 50000, 'GBP');
      expect(late.last.entryIds, ['d']);
      expect(late.last.text, contains('if dated on or before 2026-11-25'));
    });

    test('nothing found says what to look for', () {
      final h = gapHints([line('a', '2026-11-02', 'Gym', -3000)], '2026-11-25', 777, 'GBP');
      expect(h.single.entryIds, isEmpty);
      expect(h.single.text, contains('£7.77'));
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

    test('month end lists what is left', () async {
      final card = await ledger.saveAccount(name: 'Amex', subtype: 'credit_card', commodityId: 'GBP');
      await ledger.saveBalanceCheck(bank, '2026-11-25', 233500);
      final r = await Reports.load(db, 'GBP');
      final ids = (await r.accountLedger(bank)).map((l) => l.entryId).toList();
      await ledger.setReviewed(ids, reviewed: false);
      final items = await monthEndChecklist(r, await booksFindings(r, '2026-11-29'), '2026-11-29');
      expect([for (final i in items) i.done], [false, false, true]);
      expect(items[0].detail, '3 waiting in Transactions > To review');
      expect(items[1].detail, 'None in the last 35 days for Amex');

      await ledger.setReviewed(ids);
      await ledger.saveBalanceCheck(card, '2026-11-20', 0);
      final again = await Reports.load(db, 'GBP');
      final done = await monthEndChecklist(again, await booksFindings(again, '2026-11-29'), '2026-11-29');
      expect([for (final i in done) i.done], [true, true, true]);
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
      expect(
        findings.single.hints.single.text,
        startsWith('Shop on 2026-11-20 (-£120.00) is exactly the gap'),
      );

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

  group('category suggestions', () {
    late AppDatabase db;
    late Ledger ledger;
    setUp(() async {
      db = await openTestDatabase();
      ledger = Ledger(await Store.open(db));
      await ledger.seedDefaults('GBP');
    });
    tearDown(() => db.close());

    test('suggest, apply only valid advice, then undo', () async {
      final bank = await ledger.saveAccount(name: 'Current', subtype: 'current', commodityId: 'GBP');
      final tesco = await ledger.saveEntry(
        simpleEntry(
          date: '2026-11-02',
          currency: 'GBP',
          accountId: bank,
          categoryId: uncategorizedId,
          amount: 4250,
          payee: 'TESCO',
        ),
      );
      final pay = await ledger.saveEntry(
        simpleEntry(
          date: '2026-11-01',
          currency: 'GBP',
          accountId: bank,
          categoryId: uncategorizedId,
          amount: -300000,
          payee: 'ACME LTD',
        ),
      );
      await ledger.setReviewed([tesco, pay], reviewed: false);

      final items = await reviewItems(ledger);
      expect(items.map((i) => i.entryId), [tesco, pay]);
      expect(items.first.amount, -4250);
      const cats = [
        CategoryOption('cat.groceries', 'Groceries', 'expense'),
        CategoryOption(otherIncomeId, 'Other income', 'income'),
      ];
      final brief = categoriseBrief(items, cats);
      expect(brief, contains('TESCO'));

      final advice = parseCategoryAdvice(
        {
          'items': [
            {'entry_id': tesco, 'category_id': 'cat.groceries', 'reason': 'supermarket'},
            {'entry_id': tesco, 'category_id': otherIncomeId, 'reason': 'twice'},
            {'entry_id': pay, 'category_id': 'cat.groceries', 'reason': 'wrong direction'},
            {'entry_id': 'nope', 'category_id': 'cat.groceries', 'reason': 'unknown'},
            {'entry_id': pay, 'category_id': 'cat.made_up', 'reason': 'unknown category'},
          ],
        },
        items,
        cats,
      );
      expect(advice.map((a) => (a.item.entryId, a.categoryId)), [(tesco, 'cat.groceries')]);

      Future<String> categoryOf(String id) async => (await (db.select(
        db.postings,
      )..where((p) => p.entryId.equals(id) & p.accountId.isNotValue(bank))).getSingle()).accountId;
      final applied = await applyCategoryAdvice(ledger, advice);
      expect(applied.changed, 1);
      expect(await categoryOf(tesco), 'cat.groceries');
      expect((await reviewItems(ledger)).map((i) => i.entryId), [pay]);

      await applied.undo();
      expect(await categoryOf(tesco), uncategorizedId);
      expect((await reviewItems(ledger)).map((i) => i.entryId), [tesco, pay]);
    });
  });

  group('draft from words', () {
    const accounts = [
      DraftAccount('bank', 'Monzo', 'asset', 'GBP'),
      DraftAccount('card', 'Amex', 'liability', 'GBP'),
      DraftAccount('cat.groceries', 'Groceries', 'expense', 'GBP'),
      DraftAccount(otherIncomeId, 'Other income', 'income', 'GBP'),
    ];

    test('keeps fields that fit', () {
      final d = parseDraft({
        'kind': 'spend',
        'account_id': 'bank',
        'other_id': 'cat.groceries',
        'date': '2026-11-28',
        'amount': '1,042.50',
        'payee': 'Tesco',
        'memo': '',
      }, accounts);
      expect(
        (d.kind, d.accountId, d.otherId, d.date, d.amount, d.payee),
        (DraftKind.spend, 'bank', 'cat.groceries', '2026-11-28', '1042.50', 'Tesco'),
      );
      expect(draftBrief('paid', accounts, '2026-11-29'), contains('Today: 2026-11-29.'));
    });

    test('drops what does not fit instead of guessing', () {
      final d = parseDraft({
        'kind': 'spend',
        'account_id': 'cat.groceries', // not a money account
        'other_id': otherIncomeId, // income for a spend
        'date': '2026-02-31',
        'amount': '-5',
        'payee': 'X',
        'memo': '',
      }, accounts);
      expect([d.accountId, d.otherId, d.date, d.amount], [null, null, null, null]);
      final t = parseDraft({'kind': 'transfer', 'account_id': 'bank', 'other_id': 'bank'}, accounts);
      expect((t.kind, t.accountId, t.otherId), (DraftKind.transfer, 'bank', null));
    });
  });

  group('rule suggestions', () {
    late AppDatabase db;
    late Ledger ledger;
    setUp(() async {
      db = await openTestDatabase();
      ledger = Ledger(await Store.open(db));
      await ledger.seedDefaults('GBP');
    });
    tearDown(() => db.close());

    test('only rules the past filing backs survive; undo removes them', () async {
      final bank = await ledger.saveAccount(name: 'Current', subtype: 'current', commodityId: 'GBP');
      Future<void> spend(String payee, String category) => ledger.saveEntry(
        simpleEntry(
          date: '2026-11-02',
          currency: 'GBP',
          accountId: bank,
          categoryId: category,
          amount: 1000,
          payee: payee,
        ),
      );
      await spend('TESCO STORES 2041', 'cat.groceries');
      await spend('TESCO STORES 3310', 'cat.groceries');
      await spend('AMAZON MKTP', 'cat.groceries');
      await spend('AMAZON PRIME', 'cat.entertainment');
      await spend('PRET A MANGER', 'cat.eating_out');

      final groups = await filedGroups(ledger);
      expect(groups.length, 5);
      const categories = [
        CategoryOption('cat.groceries', 'Groceries', 'expense'),
        CategoryOption('cat.eating_out', 'Eating out', 'expense'),
        CategoryOption('cat.entertainment', 'Entertainment', 'expense'),
      ];
      final advice = parseRuleAdvice(
        {
          'items': [
            {'pattern': 'tesco', 'category_id': 'cat.groceries', 'payee': 'Tesco', 'reason': 'supermarket'},
            {'pattern': 'TESCO', 'category_id': 'cat.groceries', 'payee': '', 'reason': 'duplicate'},
            // Half the AMAZON entries are filed elsewhere.
            {'pattern': 'AMAZON', 'category_id': 'cat.groceries', 'payee': '', 'reason': 'shop'},
            // Only one entry to learn from.
            {'pattern': 'PRET', 'category_id': 'cat.eating_out', 'payee': '', 'reason': 'cafe'},
            {'pattern': 'X', 'category_id': 'cat.groceries', 'payee': '', 'reason': 'too short'},
            {'pattern': 'TESCO STORES', 'category_id': 'cat.nope', 'payee': '', 'reason': 'unknown'},
          ],
        },
        groups,
        categories,
        const [],
      );
      expect([for (final a in advice) (a.pattern, a.payee, a.matched)], [('tesco', 'Tesco', 2)]);
      expect(ruleBrief(groups, categories), contains('TESCO STORES 2041 | cat.groceries | 1'));

      final r = await applyRuleAdvice(ledger, advice);
      expect(r.added, 1);
      final rules = await ledger.categoryRules();
      expect(uncovered(groups, rules).map((g) => g.text), isNot(contains('TESCO STORES 2041')));
      await r.undo();
      expect(await ledger.rules(), isEmpty);
    });
  });

  group('CSV column help', () {
    // A layout the header guess cannot place: titles in another language,
    // a title block above them, money out and in as separate columns.
    final rows = [
      ['Kontoauszug', '', '', ''],
      ['Buchungstag', 'Empfänger', 'Soll', 'Haben'],
      ['03.11.2026', 'REWE', '12,50', ''],
      ['04.11.2026', 'Gehalt', '', '2.000,00'],
    ];

    test('a sound answer reads through the normal CSV reader', () {
      final m = parseCsvMap({
        'header_row': 1,
        'date': 0,
        'amount': -1,
        'debit': 2,
        'credit': 3,
        'payee': 1,
        'memo': -1,
        'balance': -1,
        'date_order': 'dmy',
        'invert': true, // ignored without an amount column
        'decimal_separator': ',',
      }, rows)!;
      expect((m.headerRow, m.debit, m.credit, m.invert, m.balance), (1, 2, 3, false, null));
      final st = m.apply(rows, 2);
      expect(
        [for (final l in st.lines) (l.date, l.amount, l.payee)],
        [('2026-11-03', -1250, 'REWE'), ('2026-11-04', 200000, 'Gehalt')],
      );
      expect(csvMapBrief(rows).split('\n')[1], '0: Kontoauszug |  |  | ');
    });

    test('an answer without a real date and amount column is refused', () {
      Map<String, Object?> answer(int date, int amount) => {
        'header_row': 99,
        'date': date,
        'amount': amount,
        'debit': -1,
        'credit': -1,
        'payee': 7,
        'memo': -1,
        'balance': -1,
        'date_order': 'dmy',
        'invert': false,
        'decimal_separator': '.',
      };
      expect(parseCsvMap(answer(9, 2), rows), isNull); // no such column
      expect(parseCsvMap(answer(0, -1), rows), isNull); // no amount
      expect(parseCsvMap(answer(2, 2), rows), isNull); // date and amount the same
      final ok = parseCsvMap(answer(0, 2), rows)!;
      expect((ok.headerRow, ok.payee), (-1, null));
    });
  });
}

class _ScriptedAi implements AiProvider {
  _ScriptedAi(this.reply);
  final Map<String, Object?> Function(String system) reply;
  @override
  String get label => 'Scripted';
  @override
  bool get needsApproval => false;
  @override
  String get sendNote => '';
  @override
  Future<Map<String, Object?>> json({
    required String system,
    required String user,
    required Map<String, Object?> schema,
  }) async => reply(system);
}
