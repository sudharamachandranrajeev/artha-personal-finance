import 'dart:convert';

import 'package:brahma_core/brahma_core.dart';

import 'statement.dart';

/// RFC 4180 CSV: quoted fields, doubled quotes, CRLF/LF, any one-char
/// delimiter. Trailing empty lines are dropped.
List<List<String>> parseCsv(String text, {String? delimiter}) {
  if (text.startsWith('﻿')) text = text.substring(1);
  final d = delimiter ?? detectDelimiter(text);
  final rows = <List<String>>[];
  var row = <String>[];
  final field = StringBuffer();
  var quoted = false;
  // After a closing quote: spaces before the next delimiter are padding.
  var closed = false;
  var i = 0;
  while (i < text.length) {
    final c = text[i];
    if (quoted) {
      if (c == '"') {
        if (i + 1 < text.length && text[i + 1] == '"') {
          field.write('"');
          i++;
        } else {
          quoted = false;
          closed = true;
        }
      } else {
        field.write(c);
      }
    } else if (c == '"' && field.toString().trim().isEmpty && !closed) {
      // `, "1,234.00"`: the spaces before the quote are padding too.
      field.clear();
      quoted = true;
    } else if (c == d) {
      row.add(field.toString());
      field.clear();
      closed = false;
    } else if (c == '\n' || c == '\r') {
      if (c == '\r' && i + 1 < text.length && text[i + 1] == '\n') i++;
      row.add(field.toString());
      field.clear();
      closed = false;
      rows.add(row);
      row = <String>[];
    } else if (!(closed && (c == ' ' || c == '\t'))) {
      field.write(c);
    }
    i++;
  }
  if (field.isNotEmpty || row.isNotEmpty) {
    row.add(field.toString());
    rows.add(row);
  }
  while (rows.isNotEmpty && rows.last.every((f) => f.trim().isEmpty)) {
    rows.removeLast();
  }
  return rows;
}

/// The delimiter that splits the most lines into the same number of fields.
/// Titles and footers ("End of statement") are outvoted by the rows.
String detectDelimiter(String text) {
  final lines = const LineSplitter().convert(text).where((l) => l.trim().isNotEmpty).take(60).toList();
  var best = ',';
  var bestScore = -1;
  for (final d in const [',', ';', '\t', '|']) {
    final tally = <int, int>{};
    for (final l in lines) {
      final n = _countOutsideQuotes(l, d);
      if (n > 0) tally[n] = (tally[n] ?? 0) + 1;
    }
    if (tally.isEmpty) continue;
    final mode = tally.entries.reduce(
      (a, b) => a.value > b.value || (a.value == b.value && a.key > b.key) ? a : b,
    );
    final score = mode.value * 100 + mode.key;
    if (score > bestScore) {
      bestScore = score;
      best = d;
    }
  }
  return best;
}

/// Values of a debit/credit indicator column.
const _indicators = {'DR', 'CR', 'D', 'C', 'DEBIT', 'CREDIT', 'DB'};

bool _isDebit(String v) => const {'DR', 'D', 'DEBIT', 'DB'}.contains(v.trim().toUpperCase());

int _countOutsideQuotes(String line, String d) {
  var n = 0;
  var q = false;
  for (final c in line.split('')) {
    if (c == '"') q = !q;
    if (!q && c == d) n++;
  }
  return n;
}

/// Which column holds what. Saved per account so the next import of the same
/// bank's file needs no questions.
class CsvMapping {
  CsvMapping({
    required this.headerRow,
    required this.date,
    this.amount,
    this.debit,
    this.credit,
    this.payee,
    this.memo,
    this.ref,
    this.balance,
    this.currency,
    this.indicator,
    this.dateOrder = DateOrder.dmy,
    this.dateOrderConfirmed = true,
    this.invert = false,
    this.decimalSeparator = '.',
  });

  /// Index of the header row, or -1 when the file has none.
  int headerRow;
  int date;
  int? amount;
  int? debit;
  int? credit;
  int? payee;
  int? memo;
  int? ref;
  int? balance;
  int? currency;

  /// A column saying DR/CR (debit or credit) beside an unsigned amount.
  int? indicator;
  DateOrder dateOrder;

  /// False when the dates read both day-first and month-first: the user must
  /// pick before anything is imported.
  bool dateOrderConfirmed;

  /// Flip signs, for card exports that list spending as positive.
  bool invert;
  String decimalSeparator;

  bool get isValid => amount != null || debit != null || credit != null;

  Map<String, Object?> toJson() => {
    'headerRow': headerRow,
    'date': date,
    'amount': amount,
    'debit': debit,
    'credit': credit,
    'payee': payee,
    'memo': memo,
    'ref': ref,
    'balance': balance,
    'currency': currency,
    'indicator': indicator,
    'dateOrder': dateOrder.name,
    'invert': invert,
    'decimalSeparator': decimalSeparator,
  };

  factory CsvMapping.fromJson(Map<String, Object?> j) => CsvMapping(
    headerRow: j['headerRow'] as int,
    date: j['date'] as int,
    amount: j['amount'] as int?,
    debit: j['debit'] as int?,
    credit: j['credit'] as int?,
    payee: j['payee'] as int?,
    memo: j['memo'] as int?,
    ref: j['ref'] as int?,
    balance: j['balance'] as int?,
    currency: j['currency'] as int?,
    indicator: j['indicator'] as int?,
    dateOrder: DateOrder.values.byName(j['dateOrder'] as String? ?? 'dmy'),
    // A saved mapping was either confirmed or never ambiguous.
    dateOrderConfirmed: true,
    invert: j['invert'] as bool? ?? false,
    decimalSeparator: j['decimalSeparator'] as String? ?? '.',
  );

  /// Guesses a mapping from header names, falling back to the column
  /// contents for header-less files. Returns null if no date column exists.
  static CsvMapping? guess(List<List<String>> rows) {
    if (rows.isEmpty) return null;
    CsvMapping? m;
    for (var r = 0; r < rows.length && r < 15 && m == null; r++) {
      m = _fromHeader(rows, r);
    }
    m ??= _fromContent(rows);
    if (m == null) return null;
    final body = rows.skip(m.headerRow + 1).toList();
    m.dateOrderConfirmed = !ambiguousDates(body.map((r) => m!.date < r.length ? r[m.date] : ''));
    if (m.amount != null) {
      final used = {m.date, m.amount, m.payee, m.memo, m.ref, m.balance, m.currency};
      final width = body.fold(0, (w, r) => r.length > w ? r.length : w);
      for (var c = 0; c < width; c++) {
        if (used.contains(c)) continue;
        final values = [
          for (final r in body)
            if (c < r.length && r[c].trim().isNotEmpty) r[c].trim().toUpperCase(),
        ];
        if (values.isNotEmpty && values.every(_indicators.contains)) {
          m.indicator = c;
          break;
        }
      }
    }
    return m;
  }

  static const _names = {
    'date': [
      'date',
      'transactiondate',
      'posteddate',
      'postingdate',
      'completeddate',
      'bookingdate',
      'valuedate',
      'txndate',
      'startdate',
      'transdate',
      // German, French, Spanish, Italian, Dutch.
      'datum',
      'buchungstag',
      'buchungsdatum',
      'valuta',
      'wertstellung',
      'fecha',
      'data',
      'dateoperation',
      'dateopration',
    ],
    'amount': [
      'amount',
      'amountgbp',
      'transactionamount',
      'value',
      'amt',
      'netamount',
      'amountinr',
      'amounteur',
      'amountusd',
      'betrag',
      'umsatz',
      'montant',
      'importe',
      'importo',
      'bedrag',
    ],
    'debit': [
      'debit',
      'debitamount',
      'paidout',
      'moneyout',
      'withdrawal',
      'withdrawals',
      'out',
      'spent',
      'withdrawalamt',
      'soll',
      'dbit',
    ],
    'credit': [
      'credit',
      'creditamount',
      'paidin',
      'moneyin',
      'deposit',
      'deposits',
      'in',
      'received',
      'depositamt',
      'haben',
      'crdit',
    ],
    'payee': [
      'name',
      'counterparty',
      'payee',
      'merchant',
      'merchantname',
      'beneficiary',
      'empfnger',
      'zahlungsempfnger',
      'begnstigter',
      'auftraggeberempfnger',
      'beneficiario',
      'tegenrekeninghouder',
    ],
    'memo': [
      'description',
      'transactiondescription',
      'details',
      'narrative',
      'memo',
      'reference',
      'particulars',
      'narration',
      'transactiondetails',
      'remarks',
      'beschreibung',
      'verwendungszweck',
      'buchungstext',
      'libell',
      'libelle',
      'concepto',
      'descrizione',
      'omschrijving',
    ],
    'ref': ['transactionid', 'id', 'fitid', 'referencenumber', 'chqrefno', 'refno'],
    'balance': [
      'balance',
      'runningbalance',
      'balancegbp',
      'closingbalance',
      'availablebalance',
      'saldo',
      'solde',
      'kontostand',
    ],
    'currency': ['currency', 'ccy', 'whrung', 'devise', 'divisa'],
  };

  static String _norm(String s) => s.toLowerCase().replaceAll(RegExp('[^a-z]'), '');

  static CsvMapping? _fromHeader(List<List<String>> rows, int r) {
    final cells = rows[r].map(_norm).toList();
    int? find(String key) {
      for (final n in _names[key]!) {
        final i = cells.indexOf(n);
        if (i >= 0) return i;
      }
      return null;
    }

    final date = find('date');
    final amount = find('amount');
    final debit = find('debit');
    final credit = find('credit');
    if (date == null || (amount == null && debit == null && credit == null)) return null;
    var payee = find('payee');
    var memo = find('memo');
    if (payee == null && memo == null) {
      // Fall back to the widest text column.
      memo = _widestText(rows.skip(r + 1), exclude: {date, ?amount, ?debit, ?credit});
    }
    if (payee == memo) payee = null;
    final dates = rows.skip(r + 1).map((row) => date < row.length ? row[date] : '');
    return CsvMapping(
      headerRow: r,
      date: date,
      amount: amount,
      debit: amount == null ? debit : null,
      credit: amount == null ? credit : null,
      payee: payee,
      memo: memo,
      ref: find('ref'),
      balance: find('balance'),
      currency: find('currency'),
      dateOrder: detectDateOrder(dates) ?? DateOrder.dmy,
      decimalSeparator: _guessDecimal(rows.skip(r + 1), amount ?? debit ?? credit!),
    );
  }

  static CsvMapping? _fromContent(List<List<String>> all) {
    // Headings in a language Artha does not know: start at the first row
    // that holds a date.
    final start = all.indexWhere((r) => r.any((v) => detectDateOrder([v.trim()]) != null));
    if (start < 0 || start > 15) return null;
    final rows = all.sublist(start);
    final width = rows.map((r) => r.length).fold(0, (a, b) => a > b ? a : b);
    bool isAmount(String v) => readAmount(v, 4) != null || readAmount(v, 4, decimalSeparator: ',') != null;
    int? date;
    final numeric = <int>[];
    for (var c = 0; c < width; c++) {
      final col = rows.map((r) => c < r.length ? r[c].trim() : '').where((v) => v.isNotEmpty).toList();
      if (col.isEmpty) continue;
      if (date == null && detectDateOrder(col) != null) {
        date = c;
      } else if (col.every(isAmount)) {
        numeric.add(c);
      }
    }
    if (date == null || numeric.isEmpty) return null;
    final dates = rows.map((r) => date! < r.length ? r[date] : '');
    return CsvMapping(
      headerRow: start - 1,
      date: date,
      amount: numeric.first,
      balance: numeric.length > 1 ? numeric.last : null,
      memo: _widestText(rows, exclude: {date, ...numeric}),
      dateOrder: detectDateOrder(dates) ?? DateOrder.dmy,
      decimalSeparator: _guessDecimal(rows, numeric.first),
    );
  }

  static int? _widestText(Iterable<List<String>> rows, {required Set<int> exclude}) {
    final width = <int, int>{};
    for (final r in rows.take(50)) {
      for (var c = 0; c < r.length; c++) {
        if (exclude.contains(c) || parseMinor(r[c], 4) != null) continue;
        width[c] = (width[c] ?? 0) + r[c].trim().length;
      }
    }
    if (width.isEmpty) return null;
    return width.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
  }

  static String _guessDecimal(Iterable<List<String>> rows, int col) {
    var comma = 0, dot = 0;
    for (final r in rows.take(100)) {
      if (col >= r.length) continue;
      final v = r[col].trim();
      if (RegExp(r',\d{2}$').hasMatch(v)) comma++;
      if (RegExp(r'\.\d{1,2}$').hasMatch(v)) dot++;
    }
    return comma > dot ? ',' : '.';
  }

  /// Applies the mapping. Lines are returned oldest first; when a balance
  /// column exists it fixes the order and yields opening/closing balances.
  ParsedStatement apply(List<List<String>> rows, int scale) {
    final warnings = <String>[];
    final problems = <String>[];
    final lines = <StatementLine>[];
    String cell(List<String> r, int? i) => i != null && i < r.length ? r[i].trim() : '';
    int? money(String v) => v.isEmpty ? null : readAmount(v, scale, decimalSeparator: decimalSeparator);

    if (!dateOrderConfirmed) {
      problems.add(
        'The dates could be day-first or month-first (is 03/04 3 April or 4 March?). '
        'Choose the date order before importing.',
      );
    }
    for (var i = headerRow + 1; i < rows.length; i++) {
      final r = rows[i];
      if (r.every((f) => f.trim().isEmpty)) continue;
      final dateText = cell(r, date);
      final day = parseDate(dateText, dateOrder);
      final amountTexts = [
        for (final c in [this.amount, debit, credit]) cell(r, c),
      ].where((v) => v.isNotEmpty).toList();
      int? amount;
      if (this.amount != null) {
        amount = money(cell(r, this.amount));
      } else {
        final out = money(cell(r, debit));
        final inn = money(cell(r, credit));
        if (out != null || inn != null) amount = (inn ?? 0).abs() - (out ?? 0).abs();
      }
      if (day == null || amount == null) {
        // A row with a date or an amount that cannot be read would be a lost
        // transaction: stop. Titles, totals and blank-dated notes are skipped.
        if (day != null && amountTexts.isNotEmpty) {
          problems.add('Row ${i + 1}: the amount "${amountTexts.join(' / ')}" cannot be read.');
        } else if (day == null && dateText.isNotEmpty && amount != null && !_looksLikeTotal(r)) {
          problems.add('Row ${i + 1}: the date "$dateText" cannot be read.');
        } else {
          warnings.add('Row ${i + 1} skipped: ${day == null ? 'no date' : 'no amount'}');
        }
        continue;
      }
      if (indicator != null) {
        final flag = cell(r, indicator);
        if (flag.isNotEmpty) amount = _isDebit(flag) ? -amount.abs() : amount.abs();
      }
      if (invert) amount = -amount;
      lines.add(
        StatementLine(
          date: day,
          amount: amount,
          payee: cell(r, payee),
          memo: cell(r, memo),
          ref: cell(r, ref),
          balance: money(cell(r, balance)),
          currency: cell(r, currency).isEmpty ? null : cell(r, currency).toUpperCase(),
        ),
      );
    }
    return orderLines(lines, warnings, problems: problems);
  }

  static bool _looksLikeTotal(List<String> r) => r.any(
    (c) => RegExp(r'\b(total|balance|brought|carried|opening|closing)\b', caseSensitive: false).hasMatch(c),
  );
}

/// Puts lines oldest first, keeping the bank's order within a day, and
/// derives opening/closing balances from a running-balance column.
///
/// With a balance column the balances decide the order: the file as given,
/// reversed, or reversed by day, whichever makes every balance follow from
/// the one before. If none does, the import is stopped at the first row
/// that does not add up. Mixed currencies also stop it.
ParsedStatement orderLines(
  List<StatementLine> lines,
  List<String> warnings, {
  List<String> problems = const [],
}) {
  final stop = [...problems];
  final checks = <String>[];
  if (lines.isEmpty) return ParsedStatement(lines: lines, warnings: warnings, problems: stop);
  final currencies = {for (final l in lines) ?l.currency};
  if (currencies.length > 1) {
    stop.add(
      'This file mixes ${(currencies.toList()..sort()).join(' and ')} amounts. '
      'Import each currency into its own account.',
    );
  }
  final withBal = lines.every((l) => l.balance != null);
  List<StatementLine> ordered;
  if (withBal) {
    final candidates = [
      lines,
      lines.reversed.toList(),
      _reverseDays(lines),
      _byDate(lines),
      _byDate(lines.reversed.toList()),
    ];
    final good = candidates.where((c) => _brokenAt(c) == null).toList();
    final sorted = good.where(_inDateOrder);
    if (good.isNotEmpty) {
      ordered = sorted.isNotEmpty ? sorted.first : good.first;
      checks.add('Running balance agrees on all ${lines.length} rows');
    } else {
      // Report against the reading that gets furthest.
      final best = candidates.reduce((a, b) => _brokenAt(a)! >= _brokenAt(b)! ? a : b);
      final i = _brokenAt(best)!;
      final l = best[i];
      stop.add(
        'The running balance does not add up at ${l.date} (${l.text.isEmpty ? 'no description' : l.text}): '
        'the row before ends at ${best[i - 1].balance}, plus ${l.amount} should give '
        '${best[i - 1].balance! + l.amount}, but the statement says ${l.balance} (amounts in minor units). '
        'A row may be missing or misread.',
      );
      ordered = _byDate(lines);
    }
  } else {
    ordered = _byDate(lines.first.date.compareTo(lines.last.date) > 0 ? lines.reversed.toList() : lines);
  }
  return ParsedStatement(
    lines: ordered,
    warnings: warnings,
    problems: stop,
    checks: checks,
    currency: currencies.length == 1 ? currencies.single : ordered.first.currency,
    openingBalance: withBal ? ordered.first.balance! - ordered.first.amount : null,
    closingBalance: withBal ? ordered.last.balance : null,
    closingDate: ordered.last.date,
  );
}

/// Index of the first line whose balance does not follow from the previous
/// one, or null when all do.
int? _brokenAt(List<StatementLine> ls) {
  for (var i = 1; i < ls.length; i++) {
    if (ls[i].balance != ls[i - 1].balance! + ls[i].amount) return i;
  }
  return null;
}

bool _inDateOrder(List<StatementLine> ls) {
  for (var i = 1; i < ls.length; i++) {
    if (ls[i].date.compareTo(ls[i - 1].date) < 0) return false;
  }
  return true;
}

/// Stable sort by date: the bank's order within a day is kept.
List<StatementLine> _byDate(List<StatementLine> ls) {
  final indexed = ls.asMap().entries.toList()
    ..sort((a, b) {
      final c = a.value.date.compareTo(b.value.date);
      return c != 0 ? c : a.key.compareTo(b.key);
    });
  return [for (final e in indexed) e.value];
}

/// Newest-first files that still list each day's rows oldest first.
List<StatementLine> _reverseDays(List<StatementLine> ls) {
  final days = <List<StatementLine>>[];
  for (final l in ls) {
    if (days.isEmpty || days.last.first.date != l.date) {
      days.add([l]);
    } else {
      days.last.add(l);
    }
  }
  return [for (final d in days.reversed) ...d];
}
