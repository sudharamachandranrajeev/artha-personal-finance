// Scanned statements and photos: each engine's output is parsed into
// positioned words, and a scan imports only with its balances verified.
import 'dart:io';
import 'dart:typed_data';

import 'package:artha/modules/finance/import/ocr.dart';
import 'package:artha/modules/finance/import/pdf_statement.dart';
import 'package:artha/modules/finance/import/pdf_text.dart';
import 'package:artha/modules/finance/import/statement.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pdf_fixture.dart';

/// A UK current-account statement whose figures all agree. [pound] puts
/// £ before the summary figures, which OCR engines often misread.
List<List<PdfText>> statement({bool pound = false}) => [
  [
    at(40, 40, 'Barclays Bank UK PLC', size: 14),
    at(300, 64, 'Sort code 20-12-34 Account number 12345678', size: 10),
    at(40, 84, 'Your statement 1 October 2026 to 31 October 2026', size: 10),
    at(40, 112, 'Start balance', size: 10),
    right(260, 112, '${pound ? '£' : ''}1,000.00', size: 10),
    at(40, 126, 'Money in', size: 10),
    right(260, 126, '${pound ? '£' : ''}2,500.00', size: 10),
    at(40, 140, 'Money out', size: 10),
    right(260, 140, '${pound ? '£' : ''}112.50', size: 10),
    at(40, 154, 'End balance', size: 10),
    right(260, 154, '${pound ? '£' : ''}3,387.50', size: 10),
    at(40, 190, 'Date', size: 10),
    at(100, 190, 'Description', size: 10),
    right(400, 190, 'Money out', size: 10),
    right(470, 190, 'Money in', size: 10),
    right(555, 190, 'Balance', size: 10),
    at(40, 208, '2 Oct', size: 10),
    at(100, 208, 'TESCO STORES 3042', size: 10),
    right(400, 208, '42.50', size: 10),
    right(555, 208, '957.50', size: 10),
    at(40, 226, '3 Oct', size: 10),
    at(100, 226, 'SALARY ACME LTD', size: 10),
    right(470, 226, '2,500.00', size: 10),
    right(555, 226, '3,457.50', size: 10),
    at(40, 244, '20 Oct', size: 10),
    at(100, 244, 'COUNCIL TAX', size: 10),
    right(400, 244, '70.00', size: 10),
    right(555, 244, '3,387.50', size: 10),
  ],
];

void main() {
  setUpAll(usePdfiumForTests);

  test('tesseract TSV becomes words with confidence', () {
    const tsv =
        'level\tpage_num\tblock_num\tpar_num\tline_num\tword_num\tleft\ttop\twidth\theight\tconf\ttext\n'
        '1\t1\t0\t0\t0\t0\t0\t0\t2480\t3508\t-1\t\n'
        '5\t1\t1\t1\t1\t1\t120\t300\t80\t30\t96.5\t2\n'
        '5\t1\t1\t1\t1\t2\t210\t300\t90\t30\t41.0\tOct\n'
        '5\t1\t1\t1\t1\t3\t900\t300\t150\t36\t88\t1,204.31\n';
    final w = parseTesseractTsv(tsv);
    expect([for (final x in w) x.text], ['2', 'Oct', '1,204.31']);
    expect(w[0].left, 120);
    expect(w[0].right, 200);
    expect(w[0].bottom, 330);
    expect(w[1].confidence, closeTo(0.41, 1e-9));
  });

  test('Windows OCR output becomes words; blank and short rows are skipped', () {
    final w = parseTabWords('27\t47\t34\t27\t01\n80\t47\t56\t27\tOct\n1\t2\t3\n5\t5\t5\t5\t \n');
    expect([for (final x in w) x.text], ['01', 'Oct']);
    expect(w[1].left, 80);
    expect(w[1].right, 136);
    expect(w[1].confidence, isNull);
  });

  test('pictures encode for each engine', () {
    final g = GrayImage(3, 2, Uint8List.fromList([0, 50, 100, 150, 200, 255]));
    final bmp = g.toBmp();
    expect(String.fromCharCodes(bmp.sublist(0, 2)), 'BM');
    expect(bmp.length, 14 + 40 + 1024 + 4 * 2, reason: 'rows padded to 4 bytes');
    expect(bmp.sublist(1078, 1081), [0, 50, 100]);
    final pgm = g.toPgm();
    expect(String.fromCharCodes(pgm.sublist(0, 11)), 'P5\n3 2\n255\n');
    expect(pgm.sublist(11), g.pixels);
    expect(g.toNv21().length, 6 + 2 * 1 * 2);
    final c = GrayImage.fromColour(Uint8List.fromList([255, 0, 0, 255, 0, 0, 255, 255]), 2, 1, bgra: true);
    expect(c.pixels[0], lessThan(c.pixels[1]), reason: 'BGRA blue is darker than red');
  });

  test('figure-shaped misreads are put right; words are not', () {
    PdfWord w(String t, double l) => PdfWord(t, l, l + 30, 0, 10, confidence: 0.9);
    String fix(List<PdfWord> ws) => fixScannedFigures(ws).map((x) => x.text).join(' ');
    expect(fix([w('El', 0), w(',OOO.OO', 32)]), '1,000.00');
    expect(fix([w('El', 0), w('12.50', 32)]), '112.50');
    expect(fix([w('1,2O4.5O', 0)]), '1,204.50');
    expect(fix([w('E42.50', 0)]), '42.50');
    expect(fix([w('Oct', 0), w('Ltd', 40), w('I', 80), w('OO', 120), w('El', 160)]), 'Oct Ltd I OO El');
    expect(fix([w('957.50', 0)]), '957.50');
    expect(
      fixScannedFigures([w('1,2O4.5O', 0)]).single.confidence,
      0,
      reason: 'a fixed figure is listed to check',
    );
    expect(fixScannedFigures([w('957.50', 0)]).single.confidence, 0.9);
    // A grouped figure split at its commas, in two or three pieces.
    expect(fix([w('25,', 0), w('165.34', 14)]), '25,165.34');
    expect(fix([w('1', 0), w(',887.74', 6)]), '1,887.74');
    expect(fix([w('1', 0), w(',OOO.OO', 6)]), '1,000.00');
    expect(fix([w('21', 0), w('779.04', 12)]), '21,779.04');
    expect(fix([w('1', 0), w('4,', 6), w('785.28', 20)]), '14,785.28');
    expect(fix([w('1', 0), w('2,', 6), w('345,', 20), w('678.90', 40)]), '12,345,678.90');
    expect(fixScannedFigures([w('25,', 0), w('165.34', 14)]).single.confidence, 0, reason: 'listed to check');
    // Words a column apart are separate: a description ending in a number
    // and a figure, or a figure and the balance.
    expect(fix([w('TAX', 0), w('1', 40), w('785.28', 300)]), 'TAX 1 785.28');
    expect(fix([w('12', 0), w('5.00', 6)]), '12 5.00', reason: 'not a split group');
    expect(fix([w('71.43', 0), w('785.28', 200)]), '71.43 785.28');
  });

  test('scanned words are scaled to page points and grouped into lines', () {
    final lines = scannedLines(1, [
      PdfWord('957.50', 2200, 2310, 866, 900, confidence: 0.95),
      PdfWord('2', 167, 180, 866, 900, confidence: 0.99),
      PdfWord('Oct', 190, 240, 868, 900, confidence: 0.6),
    ], 72 / 300);
    expect(lines, hasLength(1));
    expect(lines.single.scanned, isTrue);
    expect(lines.single.text, '2 Oct 957.50');
    expect(lines.single.words.first.left, closeTo(167 * 72 / 300, 1e-9));
    expect(unsureLines(lines), isEmpty, reason: '"Oct" has no figures');
    final shaky = scannedLines(1, [PdfWord('9S7.50', 2200, 2310, 866, 900, confidence: 0.5)], 72 / 300);
    expect(unsureLines(shaky), ['Page 1: "9S7.50"']);
  });

  test('rows no printed figure pins down are named, in any PDF', () async {
    final page = statement().single;
    Future<ParsedStatement> without(bool Function(PdfText) drop) async => parsePdfStatement(
      await readPdfLines(
        buildPdf([
          [...page]..removeWhere(drop),
        ]),
      ),
    );
    bool totals(PdfText t) => t.y == 126 || t.y == 140;
    bool end(PdfText t) => t.y == 154;
    // Opening printed, a balance on every row: all pinned without totals or closing.
    final balanced = await without((t) => totals(t) || end(t));
    expect((balanced.uncheckedRows, balanced.verified), (0, true));
    // The last row has no balance and nothing closes the statement: it is unchecked.
    final tail = await without((t) => totals(t) || end(t) || (t.y == 244 && t.x > 500));
    expect((tail.uncheckedRows, tail.verified), (1, false));
    // No balance column, only money-in totalled: every row is unchecked.
    final oneTotal = await without((t) => t.y == 140 || end(t) || t.y == 112 || (t.y >= 190 && t.x > 500));
    expect((oneTotal.uncheckedRows, oneTotal.verified), (3, false));
  });

  test('a scan must print an opening and a closing balance to import', () async {
    List<PdfLine> asScan(List<PdfLine> ls) => [for (final l in ls) PdfLine(l.page, l.words, scanned: true)];
    final page = statement().single;
    final full = parsePdfStatement(asScan(await readPdfLines(buildPdf([page]))));
    expect(full.verified, isTrue);
    // Without "Start balance", the opening would be worked back from the
    // first balance line, so a misread first row would still "agree".
    final noStart = [...page]..removeWhere((t) => t.y == 112);
    final st = parsePdfStatement(asScan(await readPdfLines(buildPdf([noStart]))));
    expect(st.problems, contains(startsWith('No opening balance could be read')));
    expect(st.verified, isFalse);
    // As a text PDF the money-in and money-out totals still check every row.
    expect(parsePdfStatement(await readPdfLines(buildPdf([noStart]))).verified, isTrue);
    // Without them only a worked-back opening "checks" the first row, so the
    // user confirms it.
    final bare = [...noStart]..removeWhere((t) => t.y == 126 || t.y == 140);
    final text = parsePdfStatement(await readPdfLines(buildPdf([bare])));
    expect(text.problems, isEmpty);
    expect((text.uncheckedRows, text.verified), (1, false));
    // A scan must also print its closing balance.
    final noEnd = [...page]..removeWhere((t) => t.y == 154);
    final scanNoEnd = parsePdfStatement(asScan(await readPdfLines(buildPdf([noEnd]))));
    expect(scanNoEnd.problems, contains(startsWith('No closing balance could be read')));
  });

  Future<(ParsedStatement, ParsedStatement)> scanAndRead({required bool pound}) async {
    final text = buildPdf(statement(pound: pound));
    final scan = buildScanPdf(await scanPages(text));
    // A real scan: the PDF has no text, only a picture.
    await expectLater(readPdfLines(scan), throwsA(isA<StatementFormatException>()));
    final lines = await readPdfLines(scan, ocr: WindowsOcr());
    expect(lines.every((l) => l.scanned), isTrue);
    return (parsePdfStatement(lines), parsePdfStatement(await readPdfLines(text)));
  }

  List<(String, int, String)> rows(ParsedStatement st) => [
    for (final l in st.lines) (l.date, l.amount, l.payee),
  ];

  test(
    'a scanned statement reads back exactly, with every balance verified (Windows OCR)',
    () async {
      final (st, fromText) = await scanAndRead(pound: false);
      expect(st.problems, isEmpty);
      expect(st.verified, isTrue);
      expect(rows(st), rows(fromText));
      expect(rows(st), hasLength(3));
      expect(st.openingBalance, 100000);
      expect(st.closingBalance, 338750);
      expect(st.sortCode, '20-12-34');
    },
    skip: Platform.isWindows ? false : 'Windows OCR runs only on Windows',
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'a misread £ figure on a scan is refused, never imported wrong (Windows OCR)',
    () async {
      final (st, fromText) = await scanAndRead(pound: true);
      expect(rows(st), rows(fromText), reason: 'every row reads right');
      if (st.verified) {
        expect((st.openingBalance, st.closingBalance), (100000, 338750));
      } else {
        expect(st.problems, isNotEmpty, reason: 'a disagreement is named, and blocks the import');
      }
    },
    skip: Platform.isWindows ? false : 'Windows OCR runs only on Windows',
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'a scanned statement reads back with tesseract',
    () async {
      final scan = buildScanPdf(await scanPages(buildPdf(statement())));
      final st = parsePdfStatement(await readPdfLines(scan, ocr: TesseractOcr()));
      expect(st.problems, isEmpty);
      expect(st.verified, isTrue);
      expect(st.lines, hasLength(3));
    },
    skip: Platform.isLinux && Process.runSync('which', ['tesseract']).exitCode == 0
        ? false
        : 'needs tesseract on Linux',
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
