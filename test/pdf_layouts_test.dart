// PDF layouts beyond the UK: an Indian savings account (lakh grouping,
// Narration / Withdrawal / Deposit / Closing Balance columns, value date
// beside the transaction date), an Indian credit card (spends positive,
// refunds marked Cr) and a European account (1.234,56). All made up.
import 'package:artha/modules/finance/import/pdf_statement.dart';
import 'package:artha/modules/finance/import/pdf_text.dart';
import 'package:artha/modules/finance/import/statement.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pdf_fixture.dart';

Future<ParsedStatement> parse(List<List<PdfText>> pages, {int scale = 2}) async =>
    parsePdfStatement(await readPdfLines(buildPdf(pages)), scale: scale);

List<int> amounts(ParsedStatement st) => [for (final l in st.lines) l.amount];

void main() {
  setUpAll(usePdfiumForTests);

  test('Indian savings account: lakh grouping, value date, Dr/Cr columns', () async {
    final st = await parse([
      [
        at(40, 40, 'Example Bank Ltd', size: 12),
        at(40, 60, 'Account No : 50100123456789'),
        at(40, 75, 'Statement of account from 01/10/2026 to 31/10/2026'),
        at(40, 100, 'Opening Balance'),
        right(200, 100, '1,00,000.00'),
        at(40, 140, 'Date'),
        at(90, 140, 'Narration'),
        at(260, 140, 'Chq./Ref.No.'),
        at(330, 140, 'Value Dt'),
        right(430, 140, 'Withdrawal Amt.'),
        right(500, 140, 'Deposit Amt.'),
        right(575, 140, 'Closing Balance'),
        at(40, 155, '13/10/26'),
        at(90, 155, 'UPI-CORNER STORE-1234'),
        at(260, 155, '0000123456'),
        at(330, 155, '13/10/26'),
        right(430, 155, '1,250.00'),
        right(575, 155, '98,750.00'),
        at(40, 170, '14/10/26'),
        at(90, 170, 'NEFT CR-EXAMPLE EMPLOYER'),
        at(260, 170, 'N2871234'),
        at(330, 170, '14/10/26'),
        right(500, 170, '1,25,000.00'),
        right(575, 170, '2,23,750.00'),
        at(40, 185, '15/10/26'),
        at(90, 185, 'ATM WDL'),
        at(260, 185, '0000999'),
        at(330, 185, '15/10/26'),
        right(430, 185, '10,000.00'),
        right(575, 185, '2,13,750.00'),
        at(40, 220, 'Closing Balance'),
        right(200, 220, '2,13,750.00'),
      ],
    ]);
    expect(st.problems, isEmpty);
    expect(amounts(st), [-125000, 12500000, -1000000]);
    expect([for (final l in st.lines) l.date], ['2026-10-13', '2026-10-14', '2026-10-15']);
    expect(st.closingBalance, 21375000);
    expect(st.verified, isTrue);
  });

  test('Indian credit card: spends positive, refunds Cr', () async {
    final st = await parse([
      [
        at(40, 40, 'Example Card Services', size: 12),
        at(40, 60, 'Credit Card No. XXXX XXXX XXXX 4321'),
        at(40, 75, 'Statement Date 20/10/2026'),
        at(40, 130, 'Date'),
        at(120, 130, 'Transaction Details'),
        right(560, 130, 'Amount (in Rs.)'),
        at(40, 145, '13/10/2026'),
        at(120, 145, 'FUEL STATION'),
        right(560, 145, '2,500.00'),
        at(40, 160, '14-Oct-2026'),
        at(120, 160, 'ONLINE STORE REFUND'),
        right(560, 160, '499.00 Cr'),
        at(40, 175, '15-Oct-26'),
        at(120, 175, 'RESTAURANT'),
        right(560, 175, '1,20,000.00'),
      ],
    ]);
    expect(st.isCard, isTrue);
    expect(amounts(st), [-250000, 49900, -12000000]);
    expect([for (final l in st.lines) l.date], ['2026-10-13', '2026-10-14', '2026-10-15']);
  });

  test('European account: 1.234,56 amounts, dd.mm.yyyy dates', () async {
    final st = await parse([
      [
        at(40, 40, 'Beispiel Bank', size: 12),
        at(40, 130, 'Date'),
        at(110, 130, 'Description'),
        right(420, 130, 'Debit'),
        right(490, 130, 'Credit'),
        right(570, 130, 'Balance'),
        at(40, 145, '13.10.2026'),
        at(110, 145, 'Supermarkt'),
        right(420, 145, '1.234,56'),
        right(570, 145, '8.765,44'),
        at(40, 160, '14.10.2026'),
        at(110, 160, 'Gehalt'),
        right(490, 160, '2.000,00'),
        right(570, 160, '10.765,44'),
      ],
    ]);
    expect(st.problems, isEmpty);
    expect(amounts(st), [-123456, 200000]);
    // No opening balance is printed: it is worked back from the first
    // balance, so the first row is checked by nothing and the user confirms it.
    expect(st.checks, isNotEmpty);
    expect(st.uncheckedRows, 1);
    expect(st.verified, isFalse);
  });

  List<List<PdfText>> usd(String d1, String d2, {String ccy = r'$'}) => [
    [
      at(40, 40, 'Example Credit Union', size: 12),
      at(40, 130, 'Date'),
      at(110, 130, 'Description'),
      right(420, 130, 'Debit'),
      right(490, 130, 'Credit'),
      right(570, 130, 'Balance'),
      at(40, 145, d1),
      at(110, 145, 'Grocery'),
      right(420, 145, '${ccy}12.00'),
      right(570, 145, '${ccy}88.00'),
      at(40, 160, d2),
      at(110, 160, 'Payroll'),
      right(490, 160, '${ccy}100.00'),
      right(570, 160, '${ccy}188.00'),
    ],
  ];

  test('month-first dates are read month-first when one day is above 12', () async {
    final st = await parse(usd('03/09/2026', '03/14/2026'));
    expect([for (final l in st.lines) l.date], ['2026-03-09', '2026-03-14']);
  });

  test('all-ambiguous dollar dates stop and ask; the answer is used', () async {
    final lines = await readPdfLines(buildPdf(usd('03/09/2026', '04/09/2026')));
    expect(() => parsePdfStatement(lines), throwsA(isA<AmbiguousDatesException>()));
    final st = parsePdfStatement(lines, order: DateOrder.mdy);
    expect([for (final l in st.lines) l.date], ['2026-03-09', '2026-04-09']);
  });

  test('all-ambiguous pound dates are day-first, as UK banks print', () async {
    final st = await parse(usd('03/09/2026', '04/09/2026', ccy: '£'));
    expect([for (final l in st.lines) l.date], ['2026-09-03', '2026-09-04']);
  });
}
