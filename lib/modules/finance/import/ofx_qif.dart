import 'package:brahma_core/brahma_core.dart';

import 'csv_statement.dart' show orderLines;
import 'statement.dart';

/// OFX / QFX, both SGML (OFX 1.x, unclosed tags) and XML (OFX 2.x).
/// One statement per bank or card account in the file (STMTRS/CCSTMTRS),
/// each with its own transactions, currency, account id and ledger balance.
/// Investment statements are refused: their rows are trades, not payments.
List<ParsedStatement> parseOfxStatements(String text, int scale) {
  final upper = text.toUpperCase();
  if (!upper.contains('<OFX>')) throw StatementFormatException('Not an OFX file');
  final sections = RegExp(
    r'<(CC)?STMTRS>(.*?)(?=</(?:CC)?STMTRS>|<(?:CC)?STMTRS>|</OFX>|$)',
    caseSensitive: false,
    dotAll: true,
  ).allMatches(text).toList();
  if (sections.isEmpty) {
    if (upper.contains('<INVSTMTRS>')) {
      throw StatementFormatException(
        'This is an investment statement (trades and holdings). Artha imports bank and card statements.',
      );
    }
    return [_ofxSection(text, text, scale, isCard: false)];
  }
  final out = [for (final m in sections) _ofxSection(m.group(2)!, text, scale, isCard: m.group(1) != null)];
  if (upper.contains('<INVSTMTRS>')) {
    for (final st in out) {
      st.warnings.add('The file also holds an investment statement, which was left out.');
    }
  }
  return out;
}

/// The single statement in [text]; a file with several accounts must be
/// read with [parseOfxStatements] so each goes to its own account.
ParsedStatement parseOfx(String text, int scale) {
  final all = parseOfxStatements(text, scale);
  if (all.length > 1) {
    throw StatementFormatException('This file holds ${all.length} accounts. Import each one separately.');
  }
  return all.single;
}

ParsedStatement _ofxSection(String section, String file, int scale, {required bool isCard}) {
  String? tag(String block, String name) {
    final m = RegExp('<$name>([^<\\r\\n]*)', caseSensitive: false).firstMatch(block);
    final v = m?.group(1)?.trim();
    return v == null || v.isEmpty ? null : _unescape(v);
  }

  int? amount(String? v) =>
      v == null ? null : readAmount(v, scale) ?? readAmount(v, scale, decimalSeparator: ',');
  String? date(String? v) => v == null || v.length < 8 ? null : parseDate(v.substring(0, 8), DateOrder.ymd);

  final warnings = <String>[];
  final lines = <StatementLine>[];
  final blocks = RegExp(
    r'<STMTTRN>(.*?)(?=</STMTTRN>|<STMTTRN>|</BANKTRANLIST>)',
    caseSensitive: false,
    dotAll: true,
  ).allMatches(section);
  for (final b in blocks) {
    final body = b.group(1)!;
    final d = date(tag(body, 'DTPOSTED') ?? tag(body, 'DTUSER'));
    final a = amount(tag(body, 'TRNAMT'));
    if (d == null || a == null) {
      warnings.add('Skipped a transaction with ${d == null ? 'no date' : 'no amount'}');
      continue;
    }
    lines.add(
      StatementLine(
        date: d,
        amount: a,
        payee: tag(body, 'NAME') ?? tag(body, 'PAYEE') ?? '',
        memo: tag(body, 'MEMO') ?? '',
        ref: tag(body, 'FITID') ?? '',
      ),
    );
  }
  final cur = (tag(section, 'CURDEF') ?? tag(file, 'CURDEF'))?.toUpperCase();
  final ordered = orderLines(lines, warnings);
  final ledger = RegExp(
    r'<LEDGERBAL>(.*?)(?:</LEDGERBAL>|<AVAILBAL>|</STMTRS>|</CCSTMTRS>|$)',
    caseSensitive: false,
    dotAll: true,
  ).firstMatch(section)?.group(1);
  final closing = ledger == null ? null : amount(tag(ledger, 'BALAMT'));
  final closingDate = ledger == null ? null : date(tag(ledger, 'DTASOF'));
  return ParsedStatement(
    lines: ordered.lines,
    warnings: ordered.warnings,
    problems: ordered.problems,
    isCard: isCard,
    currency: cur,
    accountNumber: tag(section, 'ACCTID'),
    closingBalance: closing,
    closingDate: closing == null ? ordered.closingDate : (closingDate ?? ordered.closingDate),
  );
}

String _unescape(String s) => s
    .replaceAll('&amp;', '&')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'");

/// The QIF dates read both day-first and month-first: the caller must ask
/// the user and read the file again with the chosen order.
class AmbiguousDatesException implements Exception, UserFacingError {
  AmbiguousDatesException(this.sample);

  /// A date from the file whose two readings differ, as written.
  final String sample;
  @override
  String get message => 'Is $sample day-first or month-first?';
  @override
  String toString() => message;
}

/// Quicken Interchange Format. Day/month order is detected over the whole
/// file because QIF never says which it uses; when the dates fit both,
/// [AmbiguousDatesException] asks for [order]. Each `!Type` section is its
/// own statement, named by the `!Account` block before it. Investment
/// sections are left out; a file of only those is refused.
List<ParsedStatement> parseQifStatements(String text, int scale, {DateOrder? order}) {
  final sections = <({String name, String type, List<Map<String, String>> records})>[];
  var name = '', type = '';
  var inAccountBlock = false;
  var records = <Map<String, String>>[];
  var cur = <String, String>{};
  void flush() {
    if (records.isNotEmpty) sections.add((name: name, type: type, records: records));
    records = [];
  }

  for (final raw in text.split(RegExp(r'\r?\n'))) {
    final line = raw.trimRight();
    if (line.isEmpty) continue;
    if (line.startsWith('!')) {
      final head = line.toLowerCase();
      if (head.startsWith('!account')) {
        flush();
        inAccountBlock = true;
      } else if (head.startsWith('!type:')) {
        flush();
        type = line.substring(6).trim();
        inAccountBlock = false;
      }
      // !Option and !Clear lines carry no data.
      continue;
    }
    if (line == '^') {
      if (inAccountBlock) {
        name = cur['N'] ?? name;
      } else if (cur.isNotEmpty) {
        records.add(cur);
      }
      cur = {};
      continue;
    }
    final code = line[0];
    // Split transactions (S/E/$) are summarised by their total T line.
    if ('DTUPMNL'.contains(code)) cur.putIfAbsent(code, () => line.substring(1).trim());
  }
  if (cur.isNotEmpty && !inAccountBlock) records.add(cur);
  flush();
  bool investment(String t) =>
      const ['invst', 'port', 'memorized', 'cat', 'class'].any(t.toLowerCase().startsWith);
  final bank = [
    for (final s in sections)
      if (!investment(s.type)) s,
  ];
  if (bank.isEmpty) {
    throw StatementFormatException(
      sections.isNotEmpty
          ? 'This file holds no bank or card transactions (only investments or lists). '
                'Artha imports bank and card statements.'
          : 'No QIF transactions found',
    );
  }
  final allDates = [for (final s in bank) ...s.records.map((r) => _qifDate(r['D'] ?? ''))];
  if (order == null && ambiguousDates(allDates)) {
    throw AmbiguousDatesException(
      allDates.firstWhere(
        (d) => parseDate(d, DateOrder.dmy) != parseDate(d, DateOrder.mdy),
        orElse: () => allDates.first,
      ),
    );
  }
  final use = order ?? detectDateOrder(allDates) ?? DateOrder.dmy;
  final out = <ParsedStatement>[];
  for (final s in bank) {
    final warnings = <String>[];
    final problems = <String>[];
    final lines = <StatementLine>[];
    for (final r in s.records) {
      final d = parseDate(_qifDate(r['D'] ?? ''), use);
      final a = readAmount(r['T'] ?? r['U'] ?? '', scale);
      if (d == null || a == null) {
        // A record with a date or an amount is a real transaction that
        // cannot be read: stop rather than lose it.
        if (r['D'] != null || r['T'] != null || r['U'] != null) {
          problems.add(
            'A record (${r['D'] ?? 'no date'}, ${r['T'] ?? r['U'] ?? 'no amount'}) cannot be read.',
          );
        } else {
          warnings.add('Skipped an empty record');
        }
        continue;
      }
      // QIF has no transaction id; cheque numbers repeat, so they stay in memo.
      final memo = [r['M'], if (r['N'] != null) '#${r['N']}'].whereType<String>().join(' ');
      lines.add(StatementLine(date: d, amount: a, payee: r['P'] ?? '', memo: memo));
    }
    final st = orderLines(lines, warnings, problems: problems);
    out.add(
      ParsedStatement(
        lines: st.lines,
        warnings: st.warnings,
        problems: st.problems,
        institution: s.name.isEmpty ? null : s.name,
        isCard: s.type.toLowerCase() == 'ccard',
        closingDate: st.closingDate,
      ),
    );
  }
  return out;
}

/// Quicken writes 2026 as '26 and pads with spaces: "1/ 5'26".
String _qifDate(String d) => d.replaceAll("'", '/').replaceAll(' ', '');

/// The single statement in a QIF file; see [parseQifStatements].
ParsedStatement parseQif(String text, int scale, {DateOrder? order}) {
  final all = parseQifStatements(text, scale, order: order);
  if (all.length > 1) {
    throw StatementFormatException('This file holds ${all.length} accounts. Import each one separately.');
  }
  return all.single;
}
