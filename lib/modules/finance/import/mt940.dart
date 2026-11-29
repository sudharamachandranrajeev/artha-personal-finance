/// SWIFT MT940 (end of day) and MT942 (intraday) statements, offered by many
/// European and some UK and Indian banks as ".sta", ".940" or ".txt".
///
/// One statement per message (each `:20:` block), so several accounts or
/// several days in one file stay apart. Each message's opening balance
/// (:60F:/:60M:) plus its lines must equal its closing balance
/// (:62F:/:62M:), or the statement is stopped.
library;

import 'package:brahma_core/brahma_core.dart' show addDays;

import 'csv_statement.dart' show orderLines;
import 'statement.dart';

bool looksLikeMt940(String text) =>
    text.contains(':20:') && (text.contains(':61:') || text.contains(':60F:'));

/// :61: value date, optional entry date, mark (C, D, RC, RD), optional funds
/// code, amount with a decimal comma, transaction type, then references.
final _line61 = RegExp(r'^(\d{6})(\d{4})?(RC|RD|C|D)([A-Z])?(\d+,\d*)([NSF][A-Z0-9]{3})(.*)$', dotAll: true);

/// :60F:/:62F: mark, YYMMDD, currency, amount.
final _balance = RegExp(r'^([CD])(\d{6})([A-Z]{3})(\d+,\d*)$');

List<ParsedStatement> parseMt940(String text, int scale) {
  // Fields start with :tag: at the start of a line; continuation lines
  // belong to the field before.
  final messages = <List<(String, String)>>[];
  List<(String, String)>? cur;
  String? tag;
  final value = StringBuffer();
  void flushField() {
    if (tag != null && cur != null) cur.add((tag!, value.toString().trim()));
    tag = null;
    value.clear();
  }

  for (final raw in text.split(RegExp(r'\r?\n'))) {
    final line = raw.trimRight();
    final m = RegExp(r'^:(\d{2}[A-Z]?):(.*)$').firstMatch(line);
    if (m != null) {
      flushField();
      if (m.group(1) == '20') {
        cur = [];
        messages.add(cur);
      }
      tag = m.group(1);
      value.write(m.group(2));
    } else if (line == '-' || line.startsWith('-}') || line.startsWith('{')) {
      flushField();
    } else if (tag != null) {
      value.write('\n$line');
    }
  }
  flushField();
  if (messages.isEmpty) throw StatementFormatException('No MT940 statements found');
  return [for (final msg in messages) _message(msg, scale)];
}

int? _amount(String v, int scale) => readAmount(v, scale, decimalSeparator: ',');

String? _date(String yymmdd) => parseDate(
  '20${yymmdd.substring(0, 2)}-${yymmdd.substring(2, 4)}-${yymmdd.substring(4, 6)}',
  DateOrder.ymd,
);

ParsedStatement _message(List<(String, String)> fields, int scale) {
  final problems = <String>[];
  final checks = <String>[];
  String? account, currency;
  int? opening, closing;
  String? openingDay, closingDay;
  final lines = <StatementLine>[];

  ({int value, String? day, String ccy})? bal(String v) {
    final m = _balance.firstMatch(v.replaceAll('\n', ''));
    if (m == null) return null;
    final a = _amount(m.group(4)!, scale);
    if (a == null) return null;
    return (value: m.group(1) == 'D' ? -a : a, day: _date(m.group(2)!), ccy: m.group(3)!);
  }

  for (var i = 0; i < fields.length; i++) {
    final (tag, v) = fields[i];
    switch (tag) {
      case '25':
        account = v.split('\n').first.trim();
      case '60F' || '60M':
        final b = bal(v);
        if (b == null) {
          problems.add('The opening balance "$v" cannot be read.');
        } else {
          opening = b.value;
          // The balance before the first line: the end of the day before.
          openingDay = b.day == null ? null : addDays(b.day!, -1);
          currency = b.ccy;
        }
      case '62F' || '62M':
        final b = bal(v);
        if (b == null) {
          problems.add('The closing balance "$v" cannot be read.');
        } else {
          closing = b.value;
          closingDay = b.day;
          currency ??= b.ccy;
          if (b.ccy != currency) {
            problems.add('The closing balance is in ${b.ccy}, the opening in $currency.');
          }
        }
      case '61':
        final m = _line61.firstMatch(v);
        final a = m == null ? null : _amount(m.group(5)!, scale);
        final d = m == null ? null : _date(m.group(1)!);
        if (m == null || a == null || d == null) {
          problems.add('A statement line "${v.split('\n').first}" cannot be read.');
          continue;
        }
        final mark = m.group(3)!;
        // RC reverses a credit (money out), RD reverses a debit (money in).
        final signed = mark == 'D' || mark == 'RC' ? -a : a;
        final refs = m.group(7)!.split('\n').first;
        final bankRef = refs.contains('//') ? refs.split('//').last.trim() : '';
        final ownRef = refs.split('//').first.trim();
        final info = i + 1 < fields.length && fields[i + 1].$1 == '86'
            ? fields[i + 1].$2.replaceAll('\n', ' ').trim()
            : '';
        lines.add(
          StatementLine(
            date: d,
            amount: signed,
            memo: info.isEmpty ? (ownRef == 'NONREF' ? '' : ownRef) : info,
            ref: bankRef.isNotEmpty ? bankRef : (ownRef == 'NONREF' ? '' : ownRef),
          ),
        );
    }
  }
  final total = lines.fold(0, (t, l) => t + l.amount);
  if (opening != null && closing != null) {
    if (opening + total == closing) {
      checks.add('Opening balance plus the ${lines.length} lines equals the closing balance');
    } else {
      problems.add(
        'The lines do not add up: opening $opening plus lines $total should give ${opening + total}, '
        'but the closing balance is $closing (amounts in minor units). A line may be missing.',
      );
    }
  }
  final ordered = orderLines(lines, [], problems: problems);
  return ParsedStatement(
    lines: ordered.lines,
    warnings: ordered.warnings,
    problems: ordered.problems,
    checks: checks,
    currency: currency,
    accountNumber: account,
    openingBalance: opening,
    openingDate: openingDay,
    closingBalance: closing,
    closingDate: closingDay ?? ordered.closingDate,
  );
}
