/// ISO 20022 bank-to-customer statements: camt.053 (end of day), camt.052
/// (intraday report) and camt.054 (notifications). European and many UK
/// banks offer them as "XML" or "ISO 20022" downloads.
///
/// One statement per `<Stmt>`/`<Rpt>`/`<Ntfctn>` block, so a file covering
/// several accounts is never merged. Booked entries only; pending ones are
/// left out with a note. The opening and closing balances (OPBD/PRCD and
/// CLBD) must agree with the entries, or the statement is stopped.
library;

import 'package:brahma_core/brahma_core.dart' show addDays;
import 'package:xml/xml.dart';

import 'csv_statement.dart' show orderLines;
import 'statement.dart';

bool looksLikeCamt(String text) {
  final head = text.length > 4000 ? text.substring(0, 4000) : text;
  return head.contains('camt.05') ||
      head.contains('<BkToCstmrStmt') ||
      head.contains('<BkToCstmrAcctRpt') ||
      head.contains('<BkToCstmrDbtCdtNtfctn');
}

List<ParsedStatement> parseCamt(String text, int scale) {
  final XmlDocument doc;
  try {
    doc = XmlDocument.parse(text);
  } on XmlException catch (e) {
    throw StatementFormatException('This ISO 20022 file is damaged: ${e.message}');
  }
  final blocks = doc.descendants
      .whereType<XmlElement>()
      .where((e) => const {'Stmt', 'Rpt', 'Ntfctn'}.contains(e.localName))
      .toList();
  if (blocks.isEmpty) throw StatementFormatException('No statements found in this ISO 20022 file');
  return [for (final b in blocks) _statement(b, scale)];
}

XmlElement? _child(XmlElement? e, String name) =>
    e?.childElements.where((c) => c.localName == name).firstOrNull;

XmlElement? _path(XmlElement? e, List<String> names) {
  var cur = e;
  for (final n in names) {
    cur = _child(cur, n);
  }
  return cur;
}

String? _text(XmlElement? e, List<String> names) {
  final v = _path(e, names)?.innerText.trim();
  return v == null || v.isEmpty ? null : v;
}

/// The first descendant called [name], at any depth.
String? _deep(XmlElement e, String name) {
  final v = e.descendants
      .whereType<XmlElement>()
      .where((d) => d.localName == name)
      .firstOrNull
      ?.innerText
      .trim();
  return v == null || v.isEmpty ? null : v;
}

ParsedStatement _statement(XmlElement s, int scale) {
  final warnings = <String>[];
  final problems = <String>[];
  final checks = <String>[];
  final acct = _child(s, 'Acct');
  final iban = _text(acct, ['Id', 'IBAN']) ?? _text(acct, ['Id', 'Othr', 'Id']);
  var currency = _text(acct, ['Ccy']);

  int? amount(XmlElement? parent) {
    final a = _child(parent, 'Amt');
    if (a == null) return null;
    final ccy = a.getAttribute('Ccy');
    if (ccy != null) {
      currency ??= ccy;
      if (ccy != currency) {
        problems.add('An amount is in $ccy but the account is in $currency.');
      }
    }
    final v = readAmount(a.innerText, scale);
    if (v == null) return null;
    final debit = _text(parent, ['CdtDbtInd']) == 'DBIT';
    return debit ? -v.abs() : v.abs();
  }

  String? day(XmlElement? dt) => dt == null
      ? null
      : parseDate((_text(dt, ['Dt']) ?? _text(dt, ['DtTm']) ?? '').split('T').first, DateOrder.ymd);

  // Balances: opening (OPBD, or PRCD = previous closing) and closing (CLBD).
  int? opening, closing;
  String? openingDay, closingDay;
  for (final bal in s.childElements.where((c) => c.localName == 'Bal')) {
    final code = _text(bal, ['Tp', 'CdOrPrtry', 'Cd']);
    final v = amount(bal);
    final d = day(_child(bal, 'Dt'));
    if ((code == 'OPBD' || code == 'PRCD') && opening == null) {
      opening = v;
      // OPBD is the balance as the day opens, so it stands at the end of
      // the day before; PRCD is already dated that day.
      openingDay = d == null || code == 'PRCD' ? d : addDays(d, -1);
    } else if (code == 'CLBD') {
      closing = v;
      closingDay = d;
    }
  }

  final lines = <StatementLine>[];
  var pending = 0;
  for (final n in s.childElements.where((c) => c.localName == 'Ntry')) {
    final status = _text(n, ['Sts', 'Cd']) ?? _text(n, ['Sts']);
    if (status != null && status != 'BOOK') {
      pending++;
      continue;
    }
    final a = amount(n);
    final d = day(_child(n, 'BookgDt')) ?? day(_child(n, 'ValDt'));
    if (a == null || d == null) {
      problems.add(
        'An entry (${_text(n, ['BookgDt', 'Dt']) ?? 'no date'}, ${_text(n, ['Amt']) ?? 'no amount'}) cannot be read.',
      );
      continue;
    }
    // Reversals carry RvslInd=true: the indicator already gives the sign.
    final tx = _path(n, ['NtryDtls', 'TxDtls']);
    final party = a < 0
        ? (tx == null
              ? null
              : (_text(tx, ['RltdPties', 'Cdtr', 'Nm']) ?? _text(tx, ['RltdPties', 'Cdtr', 'Pty', 'Nm'])))
        : (tx == null
              ? null
              : (_text(tx, ['RltdPties', 'Dbtr', 'Nm']) ?? _text(tx, ['RltdPties', 'Dbtr', 'Pty', 'Nm'])));
    final info = [
      if (tx != null) ?_deep(tx, 'Ustrd'),
      ?_text(n, ['AddtlNtryInf']),
    ].join(' ').trim();
    lines.add(
      StatementLine(
        date: d,
        amount: a,
        payee: party ?? '',
        memo: info,
        ref:
            _text(n, ['AcctSvcrRef']) ??
            _text(n, ['NtryRef']) ??
            (tx == null ? '' : _deep(tx, 'AcctSvcrRef') ?? ''),
      ),
    );
  }
  if (pending > 0) warnings.add('$pending pending entr${pending == 1 ? 'y was' : 'ies were'} left out.');

  final total = lines.fold(0, (t, l) => t + l.amount);
  if (opening != null && closing != null) {
    if (opening + total == closing) {
      checks.add('Opening balance plus the ${lines.length} entries equals the closing balance');
    } else {
      problems.add(
        'The entries do not add up: opening $opening plus entries $total should give ${opening + total}, '
        'but the closing balance is $closing (amounts in minor units). An entry may be missing.',
      );
    }
  }
  final ordered = orderLines(lines, warnings, problems: problems);
  return ParsedStatement(
    lines: ordered.lines,
    warnings: ordered.warnings,
    problems: ordered.problems,
    checks: checks,
    currency: currency?.toUpperCase(),
    accountNumber: iban,
    openingBalance: opening,
    openingDate: openingDay,
    closingBalance: closing,
    closingDate: closingDay ?? ordered.closingDate,
  );
}
