// Round-trip proof for PDF statements: random made-up ledgers are printed as
// multi-page statements in a UK layout, read back, and must match to the
// penny in date order. The same pages rendered to pictures go through this
// platform's text recognition: a scan may be refused, but whatever passes
// the balance gate must be exactly right. Seeds are fixed so a failure repeats.
import 'dart:io';
import 'dart:math';

import 'package:artha/modules/finance/import/pdf_statement.dart';
import 'package:artha/modules/finance/import/pdf_text.dart';
import 'package:artha/modules/finance/import/statement.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pdf_fixture.dart';

const _payees = [
  'CORNER SHOP',
  'FISH CHIPS & CO',
  'TESCO STORES 3042',
  'COUNCIL TAX',
  'ACME LTD SALARY',
  'RENT 2026',
  'TFL TRAVEL',
  'WATER PLC',
];

const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const _monthNames = [
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];

typedef _Row = ({DateTime date, int amount, String payee});

({int opening, List<_Row> rows}) _ledger(int seed) {
  final r = Random(seed);
  var d = DateTime.utc(2026, 1 + r.nextInt(9), 1 + r.nextInt(20));
  final rows = <_Row>[];
  final n = 1 + r.nextInt(70);
  for (var i = 0; i < n; i++) {
    if (i > 0) d = d.add(Duration(days: r.nextInt(3)));
    var amount = r.nextInt(10) == 0 ? 100000 + r.nextInt(400000) : 1 + r.nextInt(20000);
    if (r.nextInt(3) != 0) amount = -amount;
    rows.add((date: d, amount: amount, payee: _payees[r.nextInt(_payees.length)]));
  }
  // Large enough that the balance never goes overdrawn.
  return (opening: 2000000 + r.nextInt(500000), rows: rows);
}

String _money(int minor) {
  final whole = (minor.abs() ~/ 100).toString();
  final b = StringBuffer();
  for (var i = 0; i < whole.length; i++) {
    if (i > 0 && (whole.length - i) % 3 == 0) b.write(',');
    b.write(whole[i]);
  }
  return '$b.${(minor.abs() % 100).toString().padLeft(2, '0')}';
}

String _long(DateTime d) => '${d.day} ${_monthNames[d.month - 1]} ${d.year}';

/// The ledger printed as statement pages, 30 rows to a page.
List<List<PdfText>> _statement(int opening, List<_Row> rows) {
  final paidIn = rows.where((x) => x.amount > 0).fold(0, (s, x) => s + x.amount);
  final paidOut = rows.where((x) => x.amount < 0).fold(0, (s, x) => s - x.amount);
  final closing = opening + paidIn - paidOut;
  List<PdfText> header() => [
    at(40, 190, 'Date', size: 10),
    at(100, 190, 'Description', size: 10),
    right(400, 190, 'Money out', size: 10),
    right(470, 190, 'Money in', size: 10),
    right(555, 190, 'Balance', size: 10),
  ];
  final pages = <List<PdfText>>[
    [
      at(40, 40, 'Example Bank UK PLC', size: 14),
      at(300, 64, 'Sort code 20-12-34 Account number 12345678', size: 10),
      at(40, 84, 'Your statement ${_long(rows.first.date)} to ${_long(rows.last.date)}', size: 10),
      at(40, 112, 'Start balance', size: 10),
      right(260, 112, _money(opening), size: 10),
      at(40, 126, 'Money in', size: 10),
      right(260, 126, _money(paidIn), size: 10),
      at(40, 140, 'Money out', size: 10),
      right(260, 140, _money(paidOut), size: 10),
      at(40, 154, 'End balance', size: 10),
      right(260, 154, _money(closing), size: 10),
      ...header(),
    ],
  ];
  var balance = opening;
  var y = 208.0;
  for (final (i, x) in rows.indexed) {
    if (i > 0 && i % 30 == 0) {
      pages.add(header());
      y = 208;
    }
    balance += x.amount;
    pages.last.addAll([
      at(40, y, '${x.date.day} ${_months[x.date.month - 1]}', size: 10),
      at(100, y, x.payee, size: 10),
      right(x.amount < 0 ? 400 : 470, y, _money(x.amount), size: 10),
      right(555, y, _money(balance), size: 10),
    ]);
    y += 18;
  }
  return pages;
}

List<(String, int)> _expected(List<_Row> rows) => [
  for (final x in rows) (x.date.toIso8601String().substring(0, 10), x.amount),
];

List<(String, int)> _read(ParsedStatement st) => [for (final l in st.lines) (l.date, l.amount)];

void main() {
  setUpAll(usePdfiumForTests);

  test('text PDF statements read back exactly, every balance verified', () async {
    for (var s = 1; s <= 40; s++) {
      final l = _ledger(s);
      final st = parsePdfStatement(await readPdfLines(buildPdf(_statement(l.opening, l.rows))));
      expect(st.problems, isEmpty, reason: 'seed $s');
      expect(st.verified, isTrue, reason: 'seed $s');
      expect(_read(st), _expected(l.rows), reason: 'seed $s');
      expect(st.openingBalance, l.opening, reason: 'seed $s');
      expect(st.closingBalance, l.opening + l.rows.fold(0, (a, x) => a + x.amount), reason: 'seed $s');
    }
  });

  final ocr = platformOcr();
  final canScan =
      Platform.isWindows || (Platform.isLinux && Process.runSync('which', ['tesseract']).exitCode == 0);
  test(
    'scanned statements are exactly right whenever they pass the balance gate',
    () async {
      var passed = 0;
      for (var s = 1; s <= 12; s++) {
        final l = _ledger(s);
        final scan = buildScanPdf(await scanPages(buildPdf(_statement(l.opening, l.rows))));
        final st = parsePdfStatement(await readPdfLines(scan, ocr: ocr));
        if (st.verified && st.problems.isEmpty) {
          passed++;
          expect(_read(st), _expected(l.rows), reason: 'seed $s passed the gate, so it must be exact');
        } else {
          expect(st.problems, isNotEmpty, reason: 'seed $s: a refusal says why');
        }
      }
      // Clean renders should mostly pass; a gate that refuses everything is no proof.
      expect(passed, greaterThanOrEqualTo(9), reason: '$passed of 12 passed');
    },
    skip: canScan ? false : 'needs Windows OCR or tesseract on Linux',
    timeout: const Timeout(Duration(minutes: 8)),
  );
}
