// Round-trip proof: random made-up ledgers are written out in every text
// format Artha reads, read back, and must match to the penny, in date order,
// with nothing lost or doubled. Seeds are fixed so a failure repeats.
import 'dart:convert';
import 'dart:math';

import 'package:archive/archive.dart';
import 'package:artha/modules/finance/domain/ledger.dart' as books;
import 'package:artha/modules/finance/import/camt.dart';
import 'package:artha/modules/finance/import/csv_statement.dart';
import 'package:artha/modules/finance/import/import_service.dart';
import 'package:artha/modules/finance/import/mt940.dart';
import 'package:artha/modules/finance/import/ofx_qif.dart';
import 'package:artha/modules/finance/import/spreadsheet.dart';
import 'package:artha/modules/finance/import/statement.dart';
import 'package:brahma_core/brahma_core.dart' show Store;
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

/// Payees that trip up writers and readers: commas, quotes, ampersands,
/// angle brackets, accents, currency signs, a leading minus, digits.
const _payees = [
  'Corner Shop',
  'Fish, Chips & Co',
  'The "Old" Bakery',
  'Café Résumé',
  'A<B> Ltd',
  'Pay £ Day',
  '-Hyphen Start',
  '2026 Rent',
  'ACME LTD SALARY',
  'O\'Brien\'s',
];

class Line {
  Line(this.date, this.amount, this.payee);
  final DateTime date;
  final int amount;
  final String payee;
}

class Ledger {
  Ledger(this.opening, this.lines);
  final int opening;
  final List<Line> lines;
  int get closing => lines.fold(opening, (b, l) => b + l.amount);
}

Ledger _ledger(int seed) {
  final r = Random(seed);
  // Start on the 13th so day-first and month-first never both fit.
  var d = DateTime.utc(2026, 1 + r.nextInt(11), 13);
  final lines = <Line>[];
  final n = 1 + r.nextInt(80);
  for (var i = 0; i < n; i++) {
    if (i > 0) d = d.add(Duration(days: r.nextInt(4)));
    final big = r.nextInt(10) == 0;
    var amount = big ? 100000 + r.nextInt(50000000) : 1 + r.nextInt(20000);
    if (r.nextInt(3) != 0) amount = -amount;
    lines.add(Line(d, amount, _payees[r.nextInt(_payees.length)]));
    // Exact repeats on the same day happen (two coffees); keep them.
    if (r.nextInt(12) == 0) lines.add(Line(d, amount, lines.last.payee));
  }
  return Ledger(r.nextInt(500000) - 100000, lines);
}

String _iso(DateTime d) => d.toIso8601String().substring(0, 10);
String _two(int v) => v.toString().padLeft(2, '0');
String _dmy(DateTime d, [String sep = '/']) => '${_two(d.day)}$sep${_two(d.month)}$sep${d.year}';

/// Minor units as text: 123456 -> "1,234.56" (or "1.234,56" for [euro]).
String _money(int minor, {bool group = false, bool euro = false, bool sign = true}) {
  final neg = minor < 0;
  final a = minor.abs();
  var whole = (a ~/ 100).toString();
  final frac = _two(a % 100);
  if (group) {
    final sep = euro ? '.' : ',';
    final b = StringBuffer();
    for (var i = 0; i < whole.length; i++) {
      if (i > 0 && (whole.length - i) % 3 == 0) b.write(sep);
      b.write(whole[i]);
    }
    whole = b.toString();
  }
  return '${neg && sign ? '-' : ''}$whole${euro ? ',' : '.'}$frac';
}

String _csvField(String s, [String delim = ',']) =>
    s.contains(delim) || s.contains('"') || s.contains('\n') ? '"${s.replaceAll('"', '""')}"' : s;

String _xml(String s) =>
    s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');

ParsedStatement _csv(String text) {
  final rows = parseCsv(text);
  final m = CsvMapping.guess(rows);
  expect(m, isNotNull, reason: 'no column mapping for:\n${text.split('\n').take(3).join('\n')}');
  return m!.apply(rows, 2);
}

// ---- writers ----

String csvSigned(Ledger l, {bool newestFirst = false, bool balance = false}) {
  final out = ['Date,Description,Amount${balance ? ',Balance' : ''}'];
  var b = l.opening;
  final rows = <String>[];
  for (final x in l.lines) {
    b += x.amount;
    rows.add([_dmy(x.date), _csvField(x.payee), _money(x.amount), if (balance) _money(b)].join(','));
  }
  out.addAll(newestFirst ? rows.reversed : rows);
  return out.join('\r\n');
}

String csvSplit(Ledger l) {
  final out = ['Date,Description,Paid out,Paid in,Balance'];
  var b = l.opening;
  for (final x in l.lines) {
    b += x.amount;
    out.add(
      [
        _iso(x.date),
        _csvField(x.payee),
        x.amount < 0 ? _csvField(_money(-x.amount, group: true)) : '',
        x.amount > 0 ? _csvField(_money(x.amount, group: true)) : '',
        _csvField(_money(b, group: true)),
      ].join(','),
    );
  }
  return out.join('\n');
}

String csvEuro(Ledger l) {
  final out = ['Datum;Beschreibung;Betrag;Saldo'];
  var b = l.opening;
  for (final x in l.lines) {
    b += x.amount;
    out.add(
      [
        _dmy(x.date, '.'),
        _csvField(x.payee, ';'),
        _money(x.amount, group: true, euro: true),
        _money(b, group: true, euro: true),
      ].join(';'),
    );
  }
  return out.join('\n');
}

String ofx(Ledger l) {
  final b = StringBuffer(
    'OFXHEADER:100\nDATA:OFXSGML\n\n<OFX><BANKMSGSRSV1><STMTTRNRS><STMTRS><CURDEF>GBP'
    '<BANKACCTFROM><ACCTID>12345678</BANKACCTFROM><BANKTRANLIST>\n',
  );
  var i = 0;
  for (final x in l.lines) {
    final d = _iso(x.date).replaceAll('-', '');
    b.write(
      '<STMTTRN><TRNTYPE>${x.amount < 0 ? 'DEBIT' : 'CREDIT'}<DTPOSTED>$d'
      '<TRNAMT>${_money(x.amount)}<FITID>F${i++}<NAME>${_xml(x.payee)}</STMTTRN>\n',
    );
  }
  b.write(
    '</BANKTRANLIST><LEDGERBAL><BALAMT>${_money(l.closing)}'
    '<DTASOF>${_iso(l.lines.last.date).replaceAll('-', '')}</LEDGERBAL></STMTRS></STMTTRNRS></BANKMSGSRSV1></OFX>',
  );
  return b.toString();
}

String qif(Ledger l) {
  final b = StringBuffer('!Type:Bank\n');
  for (final x in l.lines) {
    b.write('D${_dmy(x.date)}\nT${_money(x.amount, group: true)}\nP${x.payee}\n^\n');
  }
  return b.toString();
}

String camtXml(Ledger l) {
  String bal(String code, int v, DateTime d) =>
      '<Bal><Tp><CdOrPrtry><Cd>$code</Cd></CdOrPrtry></Tp><Amt Ccy="GBP">${_money(v.abs())}</Amt>'
      '<CdtDbtInd>${v < 0 ? 'DBIT' : 'CRDT'}</CdtDbtInd><Dt><Dt>${_iso(d)}</Dt></Dt></Bal>';
  final b = StringBuffer(
    '<?xml version="1.0" encoding="UTF-8"?>'
    '<Document xmlns="urn:iso:std:iso:20022:tech:xsd:camt.053.001.02"><BkToCstmrStmt><Stmt><Id>1</Id>'
    '<Acct><Id><IBAN>GB00TEST00000012345678</IBAN></Id><Ccy>GBP</Ccy></Acct>'
    '${bal('OPBD', l.opening, l.lines.first.date)}${bal('CLBD', l.closing, l.lines.last.date)}',
  );
  var i = 0;
  for (final x in l.lines) {
    final party = x.amount < 0 ? 'Cdtr' : 'Dbtr';
    b.write(
      '<Ntry><Amt Ccy="GBP">${_money(x.amount.abs())}</Amt><CdtDbtInd>${x.amount < 0 ? 'DBIT' : 'CRDT'}'
      '</CdtDbtInd><Sts>BOOK</Sts><BookgDt><Dt>${_iso(x.date)}</Dt></BookgDt><AcctSvcrRef>C${i++}</AcctSvcrRef>'
      '<NtryDtls><TxDtls><RltdPties><$party><Nm>${_xml(x.payee)}</Nm></$party></RltdPties></TxDtls></NtryDtls></Ntry>',
    );
  }
  b.write('</Stmt></BkToCstmrStmt></Document>');
  return b.toString();
}

String mt940Text(Ledger l) {
  String yymmdd(DateTime d) => '${_two(d.year % 100)}${_two(d.month)}${_two(d.day)}';
  String amt(int v) => _money(v.abs()).replaceAll('.', ',');
  final b = StringBuffer(
    ':20:STMT\n:25:12345678\n:28C:1/1\n'
    ':60F:${l.opening < 0 ? 'D' : 'C'}${yymmdd(l.lines.first.date)}GBP${amt(l.opening)}\n',
  );
  var i = 0;
  for (final x in l.lines) {
    b.write(
      ':61:${yymmdd(x.date)}${x.amount < 0 ? 'D' : 'C'}${amt(x.amount)}NTRFNONREF//M${i++}\n'
      ':86:${x.payee}\n',
    );
  }
  b.write(':62F:${l.closing < 0 ? 'D' : 'C'}${yymmdd(l.lines.last.date)}GBP${amt(l.closing)}\n-');
  return b.toString();
}

List<int> xlsx(Ledger l) {
  final epoch = DateTime.utc(1899, 12, 30);
  final rows = StringBuffer(
    '<row r="1"><c t="inlineStr"><is><t>Date</t></is></c><c t="inlineStr"><is><t>Description</t></is></c>'
    '<c t="inlineStr"><is><t>Amount</t></is></c><c t="inlineStr"><is><t>Balance</t></is></c></row>',
  );
  var b = l.opening, r = 2;
  for (final x in l.lines) {
    b += x.amount;
    // Store amounts the way Excel does: binary doubles, noise included.
    rows.write(
      '<row r="${r++}"><c s="1"><v>${x.date.difference(epoch).inDays}</v></c>'
      '<c t="inlineStr"><is><t>${_xml(x.payee)}</t></is></c>'
      '<c><v>${x.amount / 100}</v></c><c><v>${b / 100}</v></c></row>',
    );
  }
  final files = {
    'xl/workbook.xml':
        '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
        '<sheets><sheet name="S" sheetId="1" r:id="rId1"/></sheets></workbook>',
    'xl/_rels/workbook.xml.rels':
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Target="worksheets/sheet1.xml" Type="x"/></Relationships>',
    'xl/styles.xml':
        '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
        '<cellXfs><xf numFmtId="0"/><xf numFmtId="14"/></cellXfs></styleSheet>',
    'xl/worksheets/sheet1.xml':
        '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>'
        '$rows</sheetData></worksheet>',
  };
  final a = Archive();
  files.forEach((name, text) {
    final data = utf8.encode(text);
    a.addFile(ArchiveFile(name, data.length, data));
  });
  return ZipEncoder().encode(a);
}

String html(Ledger l) {
  final b = StringBuffer('<html><body><table><tr><th>Date</th><th>Details</th><th>Amount</th></tr>');
  for (final x in l.lines) {
    b.write(
      '<tr><td>${_dmy(x.date)}</td><td>${_xml(x.payee)}</td><td>${_money(x.amount, group: true)}</td></tr>',
    );
  }
  b.write('</table></body></html>');
  return b.toString();
}

// ---- checks ----

/// Exact match: same dates and amounts in the same order, every payee kept.
void _same(ParsedStatement st, Ledger l, String format, int seed) {
  final why = '$format, seed $seed';
  expect(st.problems, isEmpty, reason: why);
  expect(
    [for (final x in st.lines) '${x.date} ${x.amount}'],
    [for (final x in l.lines) '${_iso(x.date)} ${x.amount}'],
    reason: why,
  );
  for (var i = 0; i < l.lines.length; i++) {
    final got = '${st.lines[i].payee} ${st.lines[i].memo}';
    expect(got, contains(l.lines[i].payee), reason: '$why, line $i');
  }
}

/// Without a balance column the order inside one day cannot be known from a
/// newest-first file, so compare days in order and each day's amounts as a set.
void _sameByDay(ParsedStatement st, Ledger l, String format, int seed) {
  final why = '$format, seed $seed';
  expect(st.problems, isEmpty, reason: why);
  Map<String, List<int>> byDay(Iterable<(String, int)> xs) {
    final m = <String, List<int>>{};
    for (final (d, a) in xs) {
      (m[d] ??= []).add(a);
    }
    return m.map((k, v) => MapEntry(k, v..sort()));
  }

  expect([for (final x in st.lines) x.date], [for (final x in l.lines) _iso(x.date)], reason: why);
  expect(
    byDay([for (final x in st.lines) (x.date, x.amount)]),
    byDay([for (final x in l.lines) (_iso(x.date), x.amount)]),
    reason: why,
  );
}

void main() {
  const seeds = 60;

  test('CSV, signed amounts, oldest first', () {
    for (var s = 1; s <= seeds; s++) {
      final l = _ledger(s);
      _same(_csv(csvSigned(l)), l, 'csv', s);
    }
  });

  test('CSV with a running balance, newest first', () {
    for (var s = 1; s <= seeds; s++) {
      final l = _ledger(s);
      final st = _csv(csvSigned(l, newestFirst: true, balance: true));
      _same(st, l, 'csv newest-first + balance', s);
      expect(st.closingBalance, l.closing, reason: 'seed $s');
    }
  });

  test('CSV newest first without a balance', () {
    for (var s = 1; s <= seeds; s++) {
      final l = _ledger(s);
      _sameByDay(_csv(csvSigned(l, newestFirst: true)), l, 'csv newest-first', s);
    }
  });

  test('CSV with Paid out / Paid in columns and grouped amounts', () {
    for (var s = 1; s <= seeds; s++) {
      final l = _ledger(s);
      _same(_csv(csvSplit(l)), l, 'csv split', s);
    }
  });

  test('European CSV: semicolons, 1.234,56, dd.mm.yyyy', () {
    for (var s = 1; s <= seeds; s++) {
      final l = _ledger(s);
      _same(_csv(csvEuro(l)), l, 'csv euro', s);
    }
  });

  test('OFX', () {
    for (var s = 1; s <= seeds; s++) {
      final l = _ledger(s);
      final st = parseOfx(ofx(l), 2);
      _same(st, l, 'ofx', s);
      expect(st.closingBalance, l.closing, reason: 'seed $s');
    }
  });

  test('QIF', () {
    for (var s = 1; s <= seeds; s++) {
      final l = _ledger(s);
      _same(parseQif(qif(l), 2), l, 'qif', s);
    }
  });

  test('camt.053', () {
    for (var s = 1; s <= seeds; s++) {
      final l = _ledger(s);
      final st = parseCamt(camtXml(l), 2).single;
      _same(st, l, 'camt', s);
      expect((st.openingBalance, st.closingBalance), (l.opening, l.closing), reason: 'seed $s');
    }
  });

  test('MT940', () {
    for (var s = 1; s <= seeds; s++) {
      final l = _ledger(s);
      final st = parseMt940(mt940Text(l), 2).single;
      _same(st, l, 'mt940', s);
      expect(st.closingBalance, l.closing, reason: 'seed $s');
    }
  });

  test('Excel .xlsx with serial dates and binary-double amounts', () {
    for (var s = 1; s <= seeds; s++) {
      final l = _ledger(s);
      final rows = (readZip(xlsx(l)) as SheetRows).rows;
      _same(CsvMapping.guess(rows)!.apply(rows, 2), l, 'xlsx', s);
    }
  });

  test('HTML-table export', () {
    for (var s = 1; s <= seeds; s++) {
      final l = _ledger(s);
      final rows = htmlTableRows(html(l));
      _same(CsvMapping.guess(rows)!.apply(rows, 2), l, 'html', s);
    }
  });

  test('every format agrees on the same ledger', () {
    final l = _ledger(7);
    String key(ParsedStatement st) => [for (final x in st.lines) '${x.date}|${x.amount}'].join(',');
    final all = {
      'csv': key(_csv(csvSigned(l))),
      'ofx': key(parseOfx(ofx(l), 2)),
      'qif': key(parseQif(qif(l), 2)),
      'camt': key(parseCamt(camtXml(l), 2).single),
      'mt940': key(parseMt940(mt940Text(l), 2).single),
    };
    expect(all.values.toSet(), hasLength(1), reason: all.toString());
  });

  test('overlapping files, in the same and in different formats, add nothing twice', () async {
    for (var s = 1; s <= 8; s++) {
      // No opening balance, so each file's closing balance agrees with the books.
      final full = _ledger(s);
      final l = Ledger(0, full.lines);
      if (l.lines.length < 4) continue;
      final db = await openTestDatabase();
      final ledger = books.Ledger(await Store.open(db));
      await ledger.seedDefaults('GBP');
      final svc = ImportService(ledger);
      final bank = await ledger.saveAccount(name: 'Bank', subtype: 'current', commodityId: 'GBP');
      final n = l.lines.length, a = n * 2 ~/ 3, b = n ~/ 3;
      final first = Ledger(0, l.lines.sublist(0, a));
      final second = Ledger(0, l.lines.sublist(b));
      var created = 0;
      // CSV of the first two thirds, then the same CSV again, then OFX of
      // the last two thirds, then the whole ledger as MT940.
      created += (await svc.commit(await svc.plan(bank, _csv(csvSigned(first))))).created;
      created += (await svc.commit(await svc.plan(bank, _csv(csvSigned(first))))).created;
      created += (await svc.commit(await svc.plan(bank, parseOfx(ofx(second), 2)))).created;
      created += (await svc.commit(await svc.plan(bank, parseMt940(mt940Text(l), 2).single))).created;
      expect(created, n, reason: 'seed $s');
      final bal = await ledger.balances();
      expect(bal[bank]?.amount, l.closing, reason: 'seed $s');
      await db.close();
    }
  });
}
