import 'dart:convert';
import 'dart:math' as math;

import 'package:brahma_core/brahma_core.dart';
import 'package:drift/drift.dart';

import '../../../db/database.dart';
import '../domain/ledger.dart';
import '../portfolio/portfolio.dart';
import '../reports/reports.dart';
import 'catalogue.dart';
import 'categorizer.dart';
import 'money_check.dart' show SpendItem;

/// A categorised transaction as the pattern finders see it. [amount] is the
/// money flow: negative out, positive in (base currency).
class Txn {
  const Txn(this.date, this.text, this.amount, this.categoryId);
  final String date;
  final String text;
  final int amount;
  final String categoryId;
}

enum Cadence {
  weekly(7, 6, 8),
  monthly(30, 26, 35),
  quarterly(91, 84, 98),
  yearly(365, 350, 380);

  const Cadence(this.days, this.min, this.max);
  final int days;
  final int min;
  final int max;

  /// Monthly equivalent of one payment.
  int perMonth(int amount) => switch (this) {
    monthly => amount,
    quarterly => (amount / 3).round(),
    yearly => (amount / 12).round(),
    weekly => (amount * 365 / 7 / 12).round(),
  };
}

class Recurring {
  Recurring(
    this.key,
    this.label,
    this.cadence,
    this.amount,
    this.lastDate,
    this.categoryId,
    this.count, {
    this.id,
    this.pattern,
    this.lastAmount,
    this.priceFrom,
    String? next,
  }) : nextDate =
           next ?? (cadence == Cadence.monthly ? addMonths(lastDate, 1) : addDays(lastDate, cadence.days));
  final String key;
  final String label;
  final Cadence cadence;

  /// Expected amount, negative for payments out.
  final int amount;
  final String lastDate;
  final String nextDate;
  final String categoryId;

  /// Payments seen.
  final int count;

  /// The Recurrings row of one the user added; null for one spotted in the
  /// history.
  final String? id;
  final String? pattern;
  bool get manual => id != null;

  /// The latest payment seen, when there is one.
  final int? lastAmount;

  /// Set when the latest payment changed a steady price: what it was before.
  final int? priceFrom;
}

/// The cadence occurrence of [anchor] number [n] (0 is [anchor] itself).
String _step(String anchor, Cadence c, int n) =>
    c == Cadence.monthly ? addMonths(anchor, n) : addDays(anchor, c.days * n);

/// The price before the latest of [amounts] (oldest first) when the earlier
/// two agree and the latest differs: a fixed price that changed.
int? _priceChange(List<int> amounts) {
  final n = amounts.length;
  if (n < 3 || amounts[n - 2] != amounts[n - 3] || amounts[n - 1] == amounts[n - 2]) return null;
  return amounts[n - 2];
}

int _median(List<int> xs) {
  final s = [...xs]..sort();
  return s.isEmpty ? 0 : s[s.length ~/ 2];
}

/// Payments or income that repeat at a steady interval with a steady amount.
/// Lapsed ones (overdue by more than half a cycle) are left out.
List<Recurring> detectRecurring(List<Txn> txns, String today) {
  final groups = <String, List<Txn>>{};
  for (final t in txns) {
    final tokens = Categorizer.tokenize(t.text);
    if (tokens.isEmpty || t.amount == 0) continue;
    groups.putIfAbsent('${t.amount < 0 ? '-' : '+'}${Categorizer.merchantKey(tokens)}', () => []).add(t);
  }
  final out = <Recurring>[];
  for (final MapEntry(key: key, value: g) in groups.entries) {
    if (g.length < 3) continue;
    g.sort((a, b) => a.date.compareTo(b.date));
    final gaps = [for (var i = 1; i < g.length; i++) daysBetween(g[i].date, g[i - 1].date)];
    final gap = _median(gaps);
    final cadence = Cadence.values.where((c) => gap >= c.min && gap <= c.max).firstOrNull;
    if (cadence == null) continue;
    if (gaps.where((d) => d >= cadence.min && d <= cadence.max).length * 3 < gaps.length * 2) continue;
    final amount = _median([for (final t in g) t.amount]);
    if (g.where((t) => (t.amount - amount).abs() * 5 <= amount.abs()).length * 3 < g.length * 2) continue;
    final last = g.last;
    if (daysBetween(today, last.date) > cadence.days * 3 ~/ 2) continue;
    final from = _priceChange([for (final t in g) t.amount]);
    out.add(
      Recurring(
        key,
        last.text,
        cadence,
        // After a price change the new price is what to expect.
        from == null ? amount : last.amount,
        last.date,
        last.categoryId,
        g.length,
        lastAmount: last.amount,
        priceFrom: from,
      ),
    );
  }
  out.sort((a, b) => a.cadence.perMonth(a.amount).compareTo(b.cadence.perMonth(b.amount)));
  return out;
}

/// What the recurring list shows: [detected] items, less the ones the user
/// hid, plus the ones the user added in [rows]. An added item takes over any
/// detected one whose description contains its text in the same direction,
/// and is dated from the latest payment matching that text, else from its
/// anchor date.
List<Recurring> mergeRecurring(
  List<Recurring> detected,
  List<RecurringRow> rows,
  List<Txn> txns,
  String today,
) {
  final hidden = {for (final r in rows.where((r) => r.dismissed && !r.deleted)) r.pattern};
  final added = rows.where((r) => !r.dismissed && !r.deleted && r.amount != 0).toList();
  bool covers(RecurringRow r, String text, int amount) =>
      (amount < 0) == (r.amount < 0) && text.toLowerCase().contains(r.pattern.toLowerCase());
  final out = [
    for (final d in detected)
      if (!hidden.contains(d.key) && !added.any((r) => covers(r, d.label, d.amount))) d,
  ];
  for (final r in added) {
    final cadence = Cadence.values.where((c) => c.name == r.cadence).firstOrNull ?? Cadence.monthly;
    final seen = txns.where((t) => covers(r, t.text, t.amount)).toList()
      ..sort((a, b) => a.date.compareTo(b.date));
    // The last scheduled day on or before today; the anchor itself when it
    // lies ahead.
    var n = 0;
    while (_step(r.anchorDate, cadence, n + 1).compareTo(today) <= 0) {
      n++;
    }
    final ahead = r.anchorDate.compareTo(today) > 0;
    var last = ahead ? _step(r.anchorDate, cadence, -1) : _step(r.anchorDate, cadence, n);
    var next = ahead ? r.anchorDate : _step(r.anchorDate, cadence, n + 1);
    // A payment seen since then moves the last date; one taken a few days
    // before the next scheduled day is that one, paid early.
    if (seen.isNotEmpty && seen.last.date.compareTo(last) > 0) {
      last = seen.last.date;
      if (last.compareTo(addDays(next, -math.max(1, cadence.days ~/ 6))) >= 0) {
        next = _step(r.anchorDate, cadence, ahead ? 1 : n + 2);
      }
    }
    out.add(
      Recurring(
        'manual/${r.id}',
        r.label,
        cadence,
        r.amount,
        last,
        r.categoryId,
        seen.length,
        id: r.id,
        pattern: r.pattern,
        lastAmount: seen.lastOrNull?.amount,
        priceFrom: _priceChange([for (final t in seen) t.amount]),
        next: next,
      ),
    );
  }
  out.sort((a, b) => a.cadence.perMonth(a.amount).compareTo(b.cadence.perMonth(b.amount)));
  return out;
}

class Anomaly {
  Anomaly(this.categoryId, this.month, this.amount, this.usual);
  final String categoryId;
  final String month;
  final int amount;
  final int usual;
}

/// Categories where [month]'s spending is well above the median of earlier
/// months: at least 1.5x and at least [floor] more.
List<Anomaly> detectAnomalies(
  Map<String, Map<String, int>> spendByCategoryMonth,
  String month, {
  int floor = 5000,
}) {
  final out = <Anomaly>[];
  for (final MapEntry(key: cat, value: months) in spendByCategoryMonth.entries) {
    final now = months[month] ?? 0;
    final history = [
      for (final MapEntry(key: m, value: v) in months.entries)
        if (m.compareTo(month) < 0) v,
    ];
    if (history.length < 3) continue;
    final usual = _median(history);
    if (now * 2 >= usual * 3 && now - usual >= floor) out.add(Anomaly(cat, month, now, usual));
  }
  out.sort((a, b) => (b.amount - b.usual).compareTo(a.amount - a.usual));
  return out;
}

/// Headline numbers of personal financial health, in base currency.
class Metrics {
  int netWorth = 0;
  int liquid = 0;
  int debt = 0;

  /// Averages over recent complete months.
  int monthlyIncome = 0;
  int monthlySpend = 0;

  /// The lowest total income of the recent complete months with activity.
  int lowestMonthIncome = 0;
  int monthlyEssential = 0;
  double? savingsRate;

  /// Months of essential spending the liquid money covers.
  double? emergencyMonths;
  double? creditUtilisation;
  double? debtToIncome;

  /// GBP paid into ISAs this tax year (null when the user has none).
  int? isaUsed;
}

class Insight {
  Insight(
    this.id,
    this.kind,
    this.title,
    this.body, {
    this.severity = 'info',
    this.score = 1,
    this.data = const {},
  });
  final String id;
  final String kind;
  final String title;
  final String body;

  /// good | info | warn | action
  final String severity;
  final double score;
  final Map<String, Object?> data;
}

/// Works out metrics and insights from the ledger. Nothing leaves the device.
class InsightEngine {
  InsightEngine(this.db, this.reports, this.portfolio, this.today, {this.targets = const {}});
  final AppDatabase db;
  final Reports reports;
  final Portfolio portfolio;
  final String today;
  final Map<String, int> targets;
  String get base => reports.base;

  /// Account types that get a statement every month; only these are nudged
  /// when their data gets old.
  static const _statemented = {'current', 'savings', 'cash', 'isa_cash', 'forex', 'credit_card', 'overdraft'};
  static const _liquid = {'current', 'savings', 'cash', 'isa_cash', 'forex'};
  static const _isa = {'isa_cash', 'isa_stocks', 'lisa', 'isa_ifi'};

  /// Two-leg cash <-> category entries of the last 13 months.
  Future<List<Txn>> transactions() async {
    final rows = await db
        .customSelect(
          'SELECT e.date, e.payee, e.memo, p.account_id, p.amount FROM entries e '
          'JOIN postings p ON p.entry_id = e.id JOIN accounts a ON a.id = p.account_id '
          "WHERE e.deleted = 0 AND e.date BETWEEN ? AND ? AND a.kind IN ('income', 'expense') "
          'AND e.currency = ? AND (SELECT COUNT(*) FROM postings q WHERE q.entry_id = e.id) = 2',
          variables: [Variable(addMonths(today, -13)), Variable(today), Variable(base)],
          readsFrom: {db.entries, db.postings, db.accounts},
        )
        .get();
    return [
      for (final r in rows)
        Txn(
          r.read<String>('date'),
          '${r.read<String>('payee')} ${r.read<String>('memo')}'.trim(),
          -r.read<int>('amount'),
          r.read<String>('account_id'),
        ),
    ];
  }

  /// Detected and user-added recurring payments; see [mergeRecurring].
  Future<List<Recurring>> recurring([List<Txn>? txns]) async {
    final all = txns ?? await transactions();
    return mergeRecurring(
      detectRecurring(all, today),
      await (db.select(db.recurrings)..where((r) => r.deleted.not())).get(),
      all,
      today,
    );
  }

  /// Per open account of the user's own (not holdings inside an account):
  /// the newest statement balance, imported row and any entry, on or before
  /// today.
  Future<List<({String id, String name, String? statement, String? imported, String? entry, bool nudge})>>
  freshnessRows() async {
    Future<Map<String, String>> latest(String sql) async => {
      for (final r
          in await db
              .customSelect(
                sql,
                variables: [Variable(today)],
                readsFrom: {db.entries, db.postings, db.balanceChecks},
              )
              .get())
        r.read<String>('account_id'): r.read<String>('d'),
    };
    final statements = await latest(
      'SELECT account_id, MAX(date) AS d FROM balance_checks WHERE deleted = 0 AND date <= ? '
      'GROUP BY account_id',
    );
    final imported = await latest(
      'SELECT p.account_id, MAX(e.date) AS d FROM postings p JOIN entries e ON e.id = p.entry_id '
      'WHERE e.deleted = 0 AND e.import_ref IS NOT NULL AND e.date <= ? GROUP BY p.account_id',
    );
    final entries = await latest(
      'SELECT p.account_id, MAX(e.date) AS d FROM postings p JOIN entries e ON e.id = p.entry_id '
      'WHERE e.deleted = 0 AND e.date <= ? GROUP BY p.account_id',
    );
    return [
      for (final a in reports.accounts.values)
        if ((a.kind == 'asset' || a.kind == 'liability') && !a.closed && !a.deleted && a.parentId == null)
          (
            id: a.id,
            name: a.name,
            statement: statements[a.id],
            imported: imported[a.id],
            entry: entries[a.id],
            nudge: _statemented.contains(a.subtype),
          ),
    ];
  }

  /// Every expense posting from [from] to today, in base currency at the
  /// entry day's rate (any entry currency; ones with no rate are skipped).
  Future<List<SpendItem>> spendItems(String from) async {
    final rows = await db
        .customSelect(
          'SELECT e.date, e.payee, e.memo, e.currency, p.account_id, p.value FROM postings p '
          'JOIN entries e ON e.id = p.entry_id JOIN accounts a ON a.id = p.account_id '
          "WHERE e.deleted = 0 AND e.date BETWEEN ? AND ? AND a.kind = 'expense'",
          variables: [Variable(from), Variable(today)],
          readsFrom: {db.entries, db.postings, db.accounts},
        )
        .get();
    return [
      for (final r in rows)
        if (reports.prices.convert(
              r.read<int>('value'),
              r.read<String>('currency'),
              base,
              r.read<String>('date'),
            )
            case final v?)
          SpendItem(
            r.read<String>('date'),
            (r.read<String>('payee').trim().isEmpty ? r.read<String>('memo') : r.read<String>('payee'))
                .trim(),
            v,
            r.read<String>('account_id'),
          ),
    ];
  }

  /// Average monthly spending per expense category over the last [months]
  /// complete months, in base currency; with the months it covers.
  Future<({Map<String, int> byCategory, String from, String to})> monthlyByCategory({int months = 3}) async {
    final from = monthStart(addMonths(today, -months));
    final to = addDays(monthStart(today), -1);
    final pnl = await reports.incomeStatement(from, to);
    return (byCategory: {for (final l in pnl.expenses) l.account.id: l.amount ~/ months}, from: from, to: to);
  }

  Future<Metrics> metrics() async {
    final m = Metrics();
    final bs = await reports.balanceSheet(today);
    m.netWorth = bs.netWorth;
    m.debt = bs.totalLiabilities;
    m.liquid = bs.assets
        .where((l) => _liquid.contains(l.account.subtype))
        .fold(0, (s, l) => s + (l.baseValue ?? 0));

    // Complete months only: the current one is still running.
    final flows = (await reports.monthlyFlows(today, months: 7)).sublist(0, 6);
    final active = flows.where((f) => f.income > 0 || f.expenses > 0).toList();
    if (active.isNotEmpty) {
      final recent = active.length > 3 ? active.sublist(active.length - 3) : active;
      m.monthlyIncome = recent.fold(0, (s, f) => s + f.income) ~/ recent.length;
      m.monthlySpend = recent.fold(0, (s, f) => s + f.expenses) ~/ recent.length;
      m.lowestMonthIncome = active.map((f) => f.income).reduce((a, b) => a < b ? a : b);
      m.monthlyEssential = active.fold(0, (s, f) => s + f.essential) ~/ active.length;
      if (m.monthlyIncome > 0) m.savingsRate = (m.monthlyIncome - m.monthlySpend) / m.monthlyIncome;
      final need = m.monthlyEssential > 0 ? m.monthlyEssential : m.monthlySpend;
      if (need > 0) m.emergencyMonths = m.liquid / need;
      if (m.monthlyIncome > 0) m.debtToIncome = m.debt / (m.monthlyIncome * 12);
    }

    var limits = 0, owed = 0;
    for (final l in bs.liabilities.where((l) => l.account.subtype == 'credit_card')) {
      final limit = (jsonDecode(l.account.meta) as Map)['creditLimit'];
      if (limit is int && limit > 0) {
        limits += limit;
        owed -= l.baseValue ?? 0;
      }
    }
    if (limits > 0) m.creditUtilisation = owed / limits;

    // ISA subscriptions: money paid in from outside the ISAs this UK tax
    // year. Opening balances (an equity leg), transfers between ISAs and
    // interest or dividends earned inside them are not subscriptions.
    if (reports.accounts.values.any((a) => _isa.contains(a.subtype))) {
      final r = await db
          .customSelect(
            'SELECT COALESCE(SUM(p.amount), 0) AS paid FROM postings p JOIN entries e ON e.id = p.entry_id '
            'JOIN accounts a ON a.id = p.account_id '
            "WHERE e.deleted = 0 AND e.date BETWEEN ? AND ? AND a.subtype IN ('isa_cash','isa_stocks','lisa','isa_ifi') "
            "AND a.commodity_id = 'GBP' AND p.amount > 0 AND NOT EXISTS (SELECT 1 FROM postings q "
            'JOIN accounts b ON b.id = q.account_id WHERE q.entry_id = e.id AND q.id <> p.id '
            "AND (b.subtype IN ('isa_cash','isa_stocks','lisa','isa_ifi','security') OR b.kind IN ('income', 'equity')))",
            variables: [Variable(ukTaxYearStart(today)), Variable(today)],
            readsFrom: {db.postings, db.entries, db.accounts},
          )
          .getSingle();
      m.isaUsed = r.read<int>('paid');
    }
    return m;
  }

  Future<List<Insight>> generate() async {
    final m = await metrics();
    final out = <Insight>[];
    final txns = await transactions();
    String name(String id) => reports.accounts[id]?.name ?? id;

    // Spending habits.
    for (final r in await recurring(txns)) {
      final monthly = r.cadence.perMonth(r.amount).abs();
      out.add(
        Insight(
          'recurring/${r.key}',
          r.amount < 0 ? 'recurring' : 'income_pattern',
          r.label,
          '${r.cadence.name[0].toUpperCase()}${r.cadence.name.substring(1)}, next around ${r.nextDate}',
          score: 0.3 + math.min(monthly / 100000, 1) * 0.4,
          data: {
            'amount': r.amount,
            'cadence': r.cadence.name,
            'next': r.nextDate,
            'category': r.categoryId,
            'monthly': monthly,
          },
        ),
      );
    }
    final spend = <String, Map<String, int>>{};
    for (final t in txns.where((t) => t.amount < 0)) {
      spend
          .putIfAbsent(t.categoryId, () => {})
          .update(t.date.substring(0, 7), (v) => v - t.amount, ifAbsent: () => -t.amount);
    }
    for (final a in detectAnomalies(spend, today.substring(0, 7))) {
      out.add(
        Insight(
          'anomaly/${a.categoryId}/${a.month}',
          'anomaly',
          '${name(a.categoryId)} is high this month',
          '${(a.amount / math.max(a.usual, 1)).toStringAsFixed(1)}x a usual month',
          severity: 'warn',
          score: 0.7,
          data: {'category': a.categoryId, 'amount': a.amount, 'usual': a.usual},
        ),
      );
    }
    await _budgets(out, spend, name);

    // Health.
    final em = m.emergencyMonths;
    if (em != null) {
      if (em < 3) {
        out.add(
          Insight(
            'health/emergency_fund',
            'emergency_fund',
            'Build an emergency fund',
            'Cash covers ${em.toStringAsFixed(1)} months of essentials; 3-6 months is the usual cushion.',
            severity: 'action',
            score: 0.95,
            data: {'months': em, 'option': 'easy_access'},
          ),
        );
      } else if (em > 9 && m.monthlyEssential > 0) {
        final idle = m.liquid - m.monthlyEssential * 6;
        out.add(
          Insight(
            'health/idle_cash',
            'idle_cash',
            'Cash beyond a 6-month cushion',
            'About ${idle ~/ 100} $base could work harder: savings rates, gilts or long-term investing.',
            score: 0.6,
            data: {
              'idle': idle,
              'options': ['money_market', 'gilts', 'global_index'],
            },
          ),
        );
      }
    }
    final sr = m.savingsRate;
    if (sr != null) {
      out.add(
        Insight(
          'health/savings_rate',
          'savings_rate',
          sr >= 0.2 ? 'Strong savings rate' : (sr < 0 ? 'Spending more than earning' : 'Savings rate'),
          'Recent months saved ${(sr * 100).round()}% of income.',
          severity: sr >= 0.2 ? 'good' : (sr < 0.05 ? 'warn' : 'info'),
          score: sr < 0 ? 0.9 : 0.5,
          data: {'rate': sr},
        ),
      );
    }
    final cu = m.creditUtilisation;
    if (cu != null && cu > 0.3) {
      out.add(
        Insight(
          'health/credit_utilisation',
          'credit_utilisation',
          'Credit cards ${(cu * 100).round()}% used',
          'Keeping balances under 30% of limits helps credit scores and interest costs.',
          severity: 'warn',
          score: 0.75,
          data: {'ratio': cu},
        ),
      );
    }
    for (final a in reports.accounts.values.where((a) => a.kind == 'liability' && !a.closed)) {
      final apr = (jsonDecode(a.meta) as Map)['interestRate'];
      if (apr is num && apr >= 10) {
        out.add(
          Insight(
            'debt/${a.id}',
            'expensive_debt',
            'Pay down ${a.name} first',
            '$apr% interest is higher than most investments reliably return.',
            severity: 'action',
            score: 0.85 + math.min(apr / 1000, 0.1),
            data: {'account': a.id, 'apr': apr},
          ),
        );
      }
    }
    final isaUsed = m.isaUsed;
    if (isaUsed != null && base == 'GBP') {
      final left = UkAllowances.isa - isaUsed;
      final yearEnd = addDays(addMonths(ukTaxYearStart(today), 12), -1);
      final daysLeft = daysBetween(yearEnd, today);
      if (left < 0) {
        out.add(
          Insight(
            'isa_over/${UkAllowances.taxYear}',
            'isa_over',
            'Over the ISA allowance by £${-left ~/ 100}',
            'Paid into ISAs this tax year: £${isaUsed ~/ 100} of £${UkAllowances.isa ~/ 100}. If this is new '
                'money, not transfers or opening balances, tell your ISA provider: HMRC can remove the tax '
                'relief on the extra.',
            severity: 'action',
            score: 0.9,
            data: {'used': isaUsed, 'over': -left},
          ),
        );
      }
      if (left > 0 && daysLeft <= 90) {
        out.add(
          Insight(
            'isa/${UkAllowances.taxYear}',
            'isa_allowance',
            'ISA allowance left: £${left ~/ 100}',
            'Unused allowance is lost after $yearEnd.',
            severity: 'action',
            score: 0.8,
            data: {'left': left, 'deadline': yearEnd},
          ),
        );
      }
    }

    // Investments.
    if (targets.isNotEmpty && portfolio.total > 0) {
      final off = portfolio.drift(targets).where((d) => d.outOfBand).toList();
      if (off.isNotEmpty) {
        out.add(
          Insight(
            'portfolio/rebalance',
            'rebalance',
            'Portfolio has drifted from its targets',
            off
                .map(
                  (d) =>
                      '${assetClasses[d.assetClass] ?? d.assetClass} ${d.driftBp > 0 ? '+' : ''}${d.driftBp / 100}pp',
                )
                .join(', '),
            severity: 'action',
            score: 0.7,
            data: {for (final d in off) d.assetClass: d.driftBp},
          ),
        );
      }
    }
    final invested = portfolio.positions.where((p) => p.cost != null).toList();
    if (invested.length > 1) {
      final top = invested.first;
      final share = (top.value ?? 0) / math.max(portfolio.invested, 1);
      if (share > 0.2 && (top.commodity.assetClass ?? 'equity') == 'equity') {
        out.add(
          Insight(
            'portfolio/concentration/${top.account.id}',
            'concentration',
            '${top.commodity.name} is ${(share * 100).round()}% of investments',
            'A single holding above 20% ties results to one company or fund manager.',
            severity: 'warn',
            score: 0.6,
            data: {'account': top.account.id, 'share': share},
          ),
        );
      }
    }
    if (em != null &&
        em >= 3 &&
        !reports.accounts.values.any((a) => a.subtype == 'pension') &&
        base == 'GBP') {
      out.add(
        Insight(
          'explore/pension',
          'explore',
          'No pension recorded',
          'Pensions add tax relief and often an employer match. Add one here if you already have it.',
          score: 0.55,
          data: {'option': 'pension'},
        ),
      );
    }
    return out;
  }

  Future<void> _budgets(
    List<Insight> out,
    Map<String, Map<String, int>> spend,
    String Function(String) name,
  ) async {
    final month = today.substring(0, 7);
    for (final b in await (db.select(db.budgets)..where((b) => b.deleted.not())).get()) {
      final used = spend[b.accountId]?[month] ?? 0;
      if (b.amount > 0 && used > b.amount) {
        out.add(
          Insight(
            'budget/${b.accountId}/$month',
            'budget',
            '${name(b.accountId)} over budget',
            '${(used * 100 / b.amount).round()}% of the monthly budget used.',
            severity: 'warn',
            score: 0.8,
            data: {'category': b.accountId, 'used': used, 'budget': b.amount},
          ),
        );
      }
    }
  }
}

/// The learned knowledge base: insights become Facts the user can confirm or
/// dismiss. Dismissed facts stay dismissed; kinds the user keeps dismissing
/// rank lower, kinds they confirm rank higher.
class KnowledgeBase {
  KnowledgeBase(this.ledger);
  final Ledger ledger;
  AppDatabase get db => ledger.db;

  static const derived = 'auto';

  Future<List<Fact>> facts() => (db.select(db.facts)..where((f) => f.deleted.not())).get();

  /// Stores fresh insights and retires automatic ones that no longer apply.
  Future<void> apply(List<Insight> insights) => db.transaction(() async {
    final existing = {for (final f in await facts()) f.id: f};
    final fresh = <String>{};
    for (final i in insights) {
      fresh.add(i.id);
      final old = existing[i.id];
      if (old?.state == 'dismissed') continue;
      final data = jsonEncode({...i.data, 'severity': i.severity});
      if (old != null && old.title == i.title && old.body == i.body && old.data == data) continue;
      await ledger.store.save(
        db.facts,
        FactsCompanion.insert(
          id: i.id,
          kind: i.kind,
          title: i.title,
          body: Value(i.body),
          data: Value(data),
          state: Value(old?.state ?? derived),
          confidence: Value(i.score),
          deleted: const Value(false),
        ),
        i.id,
      );
    }
    for (final f in existing.values) {
      if (f.state == derived && !fresh.contains(f.id)) await ledger.store.remove(db.facts, f.id);
    }
  });

  Future<void> feedback(String id, {required bool useful}) async {
    final f = await (db.select(db.facts)..where((x) => x.id.equals(id))).getSingle();
    await ledger.store.save(
      db.facts,
      f.toCompanion(true).copyWith(state: Value(useful ? 'confirmed' : 'dismissed')),
      id,
    );
  }

  /// Something the user tells the app (a goal, an upcoming cost, risk appetite).
  Future<String> remember(
    String kind,
    String title, {
    String body = '',
    Map<String, Object?> data = const {},
  }) async {
    final id = 'user/${newId()}';
    await ledger.store.save(
      db.facts,
      FactsCompanion.insert(
        id: id,
        kind: kind,
        title: title,
        body: Value(body),
        data: Value(jsonEncode(data)),
        state: const Value('user'),
        deleted: const Value(false),
      ),
      id,
    );
    return id;
  }

  /// Visible facts, best first: score scaled by how the user has treated
  /// that kind before.
  Future<List<Fact>> ranked() async {
    final all = await facts();
    final weight = <String, double>{};
    for (final f in all) {
      final w = weight[f.kind] ?? 1;
      weight[f.kind] = switch (f.state) {
        'confirmed' => w * 1.2,
        'dismissed' => w * 0.5,
        _ => w,
      };
    }
    final visible = all.where((f) => f.state != 'dismissed').toList()
      ..sort((a, b) => (b.confidence * weight[b.kind]!).compareTo(a.confidence * weight[a.kind]!));
    return visible;
  }
}
