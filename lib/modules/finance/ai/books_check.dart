/// Balance sheet check: hard checks first, AI explanation second.
///
/// [booksFindings] needs no AI and always runs. When the user has turned AI
/// on, [booksBrief] gathers the detail behind each finding and [reviewBooks]
/// asks the chosen provider what probably went wrong and what to look at.
/// The answer is advice only; nothing here writes to the ledger.
library;

import 'package:brahma_core/brahma_core.dart';

import '../reports/reports.dart';
import 'ai_provider.dart';

enum Severity { info, warning, problem }

/// An exact lead for a statement gap, found without AI.
class GapHint {
  const GapHint(this.text, this.entryIds);
  final String text;
  final List<String> entryIds;
}

class BooksFinding {
  const BooksFinding(
    this.severity,
    this.title, {
    this.accountId,
    this.date,
    this.entryIds = const [],
    this.hints = const [],
  });
  final Severity severity;
  final String title;
  final String? accountId;

  /// Statement date for tally findings.
  final String? date;
  final List<String> entryIds;
  final List<GapHint> hints;
}

String _money(int minor, String code) {
  final c = currencyInfo(code);
  return formatMinor(minor, c.scale, symbol: c.symbol);
}

/// How serious a statement mismatch is on [asOf]. The ledger is the user's
/// own record, so every mismatch is shown; this only decides how loudly.
///
/// * Holdings in units (funds, shares) drift with prices and corporate
///   actions: warning.
/// * Less than one whole unit of the currency (under £1): info, most likely
///   rounding or a small fee.
/// * A statement older than 90 days: warning, it is probably settled history.
/// * Anything else: problem, likely a missing or wrong entry right now.
Severity tallySeverity(TallyRow row, String asOf) {
  final info = currencies[row.account.commodityId];
  if (info == null) return Severity.warning;
  if (BigInt.from(row.difference.abs()) < pow10(info.scale)) return Severity.info;
  if (daysBetween(asOf, row.date) > 90) return Severity.warning;
  return Severity.problem;
}

/// Checks that need no AI: broken entries, an unbalanced trial balance,
/// accounts that do not match their latest statement, missing FX rates.
/// Worst first.
Future<List<BooksFinding>> booksFindings(Reports r, String asOf) async {
  final out = <BooksFinding>[];
  final broken = await r.integrityProblems();
  if (broken.isNotEmpty) {
    out.add(
      BooksFinding(
        Severity.problem,
        '${broken.length} ${broken.length == 1 ? 'entry breaks' : 'entries break'} double entry',
        entryIds: broken,
      ),
    );
  }
  final tb = await r.trialBalance(asOf);
  for (final c in tb.currencies) {
    if (tb.debits(c) != tb.credits(c)) {
      out.add(
        BooksFinding(
          Severity.problem,
          'Trial balance in $c is off by ${_money(tb.debits(c) - tb.credits(c), c)}',
        ),
      );
    }
  }
  for (final t in await r.tally()) {
    if (t.tallied) continue;
    final code = t.account.commodityId;
    out.add(
      BooksFinding(
        tallySeverity(t, asOf),
        '${t.account.name} is ${_money(t.difference.abs(), code)} '
        '${t.difference > 0 ? 'above' : 'below'} its statement of ${t.date}',
        accountId: t.account.id,
        date: t.date,
        hints: gapHints(
          await r.accountLedger(
            t.account.id,
            from: addDays(t.date, -briefDays),
            to: addDays(t.date, timingDays),
          ),
          t.date,
          t.difference,
          code,
        ),
      ),
    );
  }
  final missing = (await r.balanceSheet(asOf)).missingRates;
  if (missing.isNotEmpty) {
    out.add(
      BooksFinding(Severity.warning, 'No exchange rate for ${missing.join(', ')}: totals leave them out'),
    );
  }
  out.sort((a, b) => b.severity.index.compareTo(a.severity.index));
  return out;
}

/// Days of ledger lines sent before each mismatched statement date.
const briefDays = 45;
const briefMaxLines = 80;

/// Days after a statement date in which a payment may be dated in the
/// ledger although the bank counted it before.
const timingDays = 5;

/// Exact leads for a gap of [difference] (ledger minus statement) on
/// [date], from the account's [lines] around that day. At most five; when
/// nothing explains it, one line saying what to look for.
List<GapHint> gapHints(List<LedgerLine> lines, String date, int difference, String code) {
  final before = [
    for (final l in lines)
      if (l.date.compareTo(date) <= 0) l,
  ];
  final out = <GapHint>[];
  String name(LedgerLine l) => l.payee.isEmpty ? (l.memo.isEmpty ? 'An entry' : l.memo) : l.payee;
  // In the ledger but perhaps not on the statement.
  for (final l in before.reversed) {
    if (l.amount == difference) {
      out.add(
        GapHint(
          '${name(l)} on ${l.date} (${_money(l.amount, code)}) is exactly the gap. Is it on the statement?',
          [l.entryId],
        ),
      );
    }
  }
  // The same payment typed twice.
  for (var i = 0; i < before.length; i++) {
    for (var j = i + 1; j < before.length; j++) {
      final a = before[i], b = before[j];
      if (a.amount == b.amount &&
          a.payee.toLowerCase() == b.payee.toLowerCase() &&
          daysBetween(a.date, b.date) <= 3) {
        out.add(
          GapHint(
            '${name(a)} (${_money(a.amount, code)}) appears twice, on ${a.date} and ${b.date}. Recorded twice?',
            [a.entryId, b.entryId],
          ),
        );
      }
    }
  }
  // Counted by the bank before the statement date, dated later here.
  for (final l in lines) {
    if (l.date.compareTo(date) > 0 && l.amount == -difference) {
      out.add(
        GapHint(
          '${name(l)} on ${l.date} (${_money(l.amount, code)}) would close the gap if dated on or before $date.',
          [l.entryId],
        ),
      );
    }
  }
  if (out.isEmpty) {
    out.add(
      GapHint(
        'No single entry explains it. Look for a missing transaction of ${_money(difference.abs(), code)}, a wrong amount, or a mistyped statement balance.',
        const [],
      ),
    );
  }
  return out.take(5).toList();
}

/// Full detail behind [findings], as the provider will see it. The user
/// reads this before it goes to Claude. Also returns every entry id in it,
/// so suggestions naming any other id can be dropped.
Future<({String text, Set<String> entryIds})> booksBrief(
  Reports r,
  List<BooksFinding> findings,
  String asOf,
) async {
  final ids = <String>{};
  final b = StringBuffer()..writeln('Books as of $asOf. Base currency ${r.base}.');
  for (var i = 0; i < findings.length; i++) {
    final f = findings[i];
    b
      ..writeln()
      ..writeln('Finding $i [${f.severity.name}]: ${f.title}');
    for (final id in f.entryIds) {
      ids.add(id);
      b.writeln('- entry $id');
    }
    for (final h in f.hints) {
      ids.addAll(h.entryIds);
      b.writeln('Exact lead: ${h.text}${h.entryIds.isEmpty ? '' : ' (entries ${h.entryIds.join(', ')})'}');
    }
    final account = f.accountId == null ? null : r.accounts[f.accountId];
    if (account == null || f.date == null) continue;
    final code = account.commodityId;
    final lines = await r.accountLedger(
      account.id,
      from: addDays(f.date!, -briefDays),
      to: addDays(f.date!, timingDays),
    );
    final shown = lines.length > briefMaxLines ? lines.sublist(lines.length - briefMaxLines) : lines;
    b.writeln(
      'Ledger of ${account.name} ($code), oldest first: entry id | date | payee | memo | '
      'status | other accounts | amount | running balance',
    );
    for (final l in shown) {
      ids.add(l.entryId);
      b.writeln(
        '${l.entryId} | ${l.date} | ${l.payee} | ${l.memo} | ${l.status} | '
        '${l.counterparts.join(', ')} | ${_money(l.amount, code)} | ${_money(l.balance, code)}',
      );
    }
    final history = await r.accountTally(account.id);
    if (history.length > 1) {
      b.writeln(
        'Earlier statement checks: ${[for (final t in history.reversed.skip(1).take(4)) '${t.date} ${t.tallied ? 'matched' : 'off by ${_money(t.difference, code)}'}'].join('; ')}',
      );
    }
  }
  return (text: b.toString().trim(), entryIds: ids);
}

const booksSystem = '''
You check a personal double-entry ledger inside the Artha app. The app has already found the problems
listed below with exact checks, with exact leads where it found any. For each finding, explain in plain English the most likely cause and
the one next step the user should take in the app. Common causes: a missing or duplicated
transaction, a transaction on the wrong date (after the statement date), a wrong amount, a transfer
recorded on one side only, a statement balance typed wrongly. When specific ledger lines look
responsible, give their entry ids exactly as shown. Never invent ids, amounts or transactions. If the
detail is not enough to tell, say so. Be short: at most three sentences per finding.''';

const booksSchema = <String, Object?>{
  'type': 'object',
  'additionalProperties': false,
  'required': ['summary', 'items'],
  'properties': {
    'summary': {'type': 'string'},
    'items': {
      'type': 'array',
      'items': {
        'type': 'object',
        'additionalProperties': false,
        'required': ['finding', 'cause', 'next_step', 'entry_ids'],
        'properties': {
          'finding': {'type': 'integer'},
          'cause': {'type': 'string'},
          'next_step': {'type': 'string'},
          'entry_ids': {
            'type': 'array',
            'items': {'type': 'string'},
          },
        },
      },
    },
  },
};

class FindingAdvice {
  const FindingAdvice(this.finding, this.cause, this.nextStep, this.entryIds);
  final int finding;
  final String cause;
  final String nextStep;
  final List<String> entryIds;
}

class BooksReview {
  const BooksReview(this.summary, this.items, {required this.by});
  final String summary;
  final List<FindingAdvice> items;

  /// Provider label, kept with the advice so the user knows its source.
  final String by;
}

/// Reads the provider's answer defensively: advice for findings that do not
/// exist and entry ids that were not in the brief are dropped.
BooksReview parseBooksReview(Map<String, Object?> json, int findings, Set<String> known, String by) {
  final items = <FindingAdvice>[];
  for (final i in (json['items'] as List?) ?? const []) {
    if (i
        case {
          'finding': final int f,
          'cause': final String cause,
          'next_step': final String next,
          'entry_ids': final List ids,
        }
        when f >= 0 && f < findings) {
      items.add(
        FindingAdvice(f, cause, next, [
          for (final id in ids)
            if (id is String && known.contains(id)) id,
        ]),
      );
    }
  }
  return BooksReview(json['summary'] is String ? json['summary'] as String : '', items, by: by);
}

/// Sends [brief] (already approved by the user when the provider needs it).
Future<BooksReview> reviewBooks(
  AiProvider ai,
  List<BooksFinding> findings,
  ({String text, Set<String> entryIds}) brief,
) async {
  final json = await ai.json(system: booksSystem, user: brief.text, schema: booksSchema);
  return parseBooksReview(json, findings.length, brief.entryIds, ai.label);
}

/// Accounts that send statements: these should get a statement balance
/// every month (cash in hand and investments do not).
const statementSubtypes = {'current', 'savings', 'isa_cash', 'forex', 'credit_card', 'overdraft'};

class MonthEndItem {
  const MonthEndItem(this.done, this.title, {this.detail = ''});
  final bool done;
  final String title;
  final String detail;
}

/// The month-end list on [asOf]: review queue empty, a recent statement
/// balance for each account that sends statements, and clean books
/// ([findings] from [booksFindings], info-level ones aside).
Future<List<MonthEndItem>> monthEndChecklist(Reports r, List<BooksFinding> findings, String asOf) async {
  final waiting =
      (await r.db
              .customSelect(
                'SELECT COUNT(*) AS n FROM entries WHERE deleted = 0 AND reviewed = 0',
                readsFrom: {r.db.entries},
              )
              .getSingle())
          .read<int>('n');
  final latest = <String, String>{
    for (final c
        in await r.db
            .customSelect(
              'SELECT account_id, MAX(date) AS d FROM balance_checks WHERE deleted = 0 GROUP BY account_id',
              readsFrom: {r.db.balanceChecks},
            )
            .get())
      c.read<String>('account_id'): c.read<String>('d'),
  };
  bool recent(String id) {
    final d = latest[id];
    return d != null && daysBetween(asOf, d) <= 35;
  }

  final stale = [
    for (final a in r.accounts.values)
      if (statementSubtypes.contains(a.subtype) && !a.closed && !recent(a.id)) a.name,
  ]..sort();
  final open = findings.where((f) => f.severity != Severity.info).length;
  return [
    MonthEndItem(
      waiting == 0,
      'Review every new transaction',
      detail: waiting == 0 ? '' : '$waiting waiting in Transactions > To review',
    ),
    MonthEndItem(
      stale.isEmpty,
      'Record this month\'s statement balances',
      detail: stale.isEmpty ? '' : 'None in the last 35 days for ${stale.join(', ')}',
    ),
    MonthEndItem(
      open == 0,
      'Books add up',
      detail: open == 0 ? '' : '$open ${open == 1 ? 'problem' : 'problems'} above',
    ),
  ];
}
