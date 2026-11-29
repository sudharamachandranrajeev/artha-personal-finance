// One test per silent mis-import found in the 2026-11-29 import audit, plus
// the gates that now stop an import instead of guessing. All data is
// made up.
import 'dart:convert';

import 'package:artha/modules/finance/domain/accounting.dart';
import 'package:artha/modules/finance/domain/ledger.dart';
import 'package:artha/modules/finance/import/csv_statement.dart';
import 'package:artha/modules/finance/import/import_service.dart';
import 'package:artha/modules/finance/import/ofx_qif.dart';
import 'package:artha/modules/finance/import/pdf_statement.dart';
import 'package:artha/modules/finance/import/statement.dart';
import 'package:brahma_core/brahma_core.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

ParsedStatement readCsv(String text) {
  final rows = parseCsv(text);
  return CsvMapping.guess(rows)!.apply(rows, 2);
}

List<int> amounts(ParsedStatement st) => [for (final l in st.lines) l.amount];

void main() {
  group('audit bugs', () {
    test('1. a reused bank ref does not drop a different payment', () async {
      final db = await openTestDatabase();
      addTearDown(db.close);
      final ledger = Ledger(await Store.open(db));
      await ledger.seedDefaults('GBP');
      final svc = ImportService(ledger);
      final bank = await ledger.saveAccount(name: 'Bank', subtype: 'current', commodityId: 'GBP');
      final st = readCsv(
        'Date,Description,Amount,Transaction ID\n'
        '13/10/2026,Cheque,-10.00,000000\n'
        '14/10/2026,Cheque,-25.00,000000\n'
        '14/10/2026,Cheque,-25.00,000000\n',
      );
      final keys = lineRefs(st.lines);
      expect(keys.toSet(), hasLength(3));
      final r = await svc.commit(await svc.plan(bank, st));
      expect(r.created, 3);
      // The same file again adds nothing.
      final again = await svc.commit(await svc.plan(bank, st));
      expect(again.created, 0);
    });

    test('2. a Unicode minus and other dashes read as minus', () {
      for (final minus in ['−', '–', '—', '﹣', '－']) {
        expect(readAmount('${minus}12.50', 2), -1250, reason: 'U+${minus.codeUnitAt(0).toRadixString(16)}');
      }
      expect(readAmount('1 234.50', 2), 123450);
      expect(readAmount('12.00 Dr.', 2), -1200);
      expect(readAmount('12.00Cr', 2), 1200);
      final st = readCsv('Date,Description,Amount\n01/10/2026,Shop,−12.50\n15/10/2026,Pay,100.00\n');
      expect(amounts(st), [-1250, 10000]);
    });

    test('3. a DR/CR indicator column sets the sign', () {
      final st = readCsv(
        'Date,Description,Amount,Type\n'
        '01/10/2026,Salary,1500.00,CR\n'
        '02/10/2026,Rent,800.00,DR\n'
        '13/10/2026,Refund,5.00,C\n'
        '14/10/2026,Card,9.99,D\n',
      );
      expect(amounts(st), [150000, -80000, 500, -999]);
    });

    test('4. mixed currencies stop the import', () {
      final st = readCsv(
        'Date,Description,Amount,Currency\n'
        '01/10/2026,Coffee,-3.00,GBP\n'
        '13/10/2026,Hotel,-120.00,EUR\n',
      );
      expect(st.problems.single, contains('EUR and GBP'));
      expect(st.verified, isFalse);
    });

    test('5. an OFX file with two accounts gives two statements', () {
      const ofx = '''
OFXHEADER:100
<OFX><BANKMSGSRSV1>
<STMTTRNRS><STMTRS><CURDEF>GBP<BANKACCTFROM><ACCTID>11112222</BANKACCTFROM>
<BANKTRANLIST><STMTTRN><DTPOSTED>20261001<TRNAMT>-5.00<FITID>a1<NAME>Shop</STMTTRN></BANKTRANLIST>
<LEDGERBAL><BALAMT>95.00<DTASOF>20261001</LEDGERBAL></STMTRS></STMTTRNRS>
<STMTTRNRS><STMTRS><CURDEF>GBP<BANKACCTFROM><ACCTID>33334444</BANKACCTFROM>
<BANKTRANLIST><STMTTRN><DTPOSTED>20261002<TRNAMT>200.00<FITID>b1<NAME>Pay</STMTTRN>
<STMTTRN><DTPOSTED>20261003<TRNAMT>-50.00<FITID>b2<NAME>Rent</STMTTRN></BANKTRANLIST>
<LEDGERBAL><BALAMT>150.00<DTASOF>20261003</LEDGERBAL></STMTRS></STMTTRNRS>
</BANKMSGSRSV1></OFX>''';
      final all = parseOfxStatements(ofx, 2);
      expect([for (final s in all) s.accountNumber], ['11112222', '33334444']);
      expect(
        [for (final s in all) amounts(s)],
        [
          [-500],
          [20000, -5000],
        ],
      );
      expect([for (final s in all) s.closingBalance], [9500, 15000]);
      expect(() => parseOfx(ofx, 2), throwsA(isA<StatementFormatException>()));
    });

    test('5b. an investment-only OFX is refused', () {
      expect(
        () => parseOfxStatements('<OFX><INVSTMTRS><INVTRANLIST></INVTRANLIST></INVSTMTRS></OFX>', 2),
        throwsA(predicate((e) => '$e'.contains('investment'))),
      );
    });

    test('6. QIF account sections stay separate; investments are left out', () {
      const qif = '''
!Account
NCurrent
TBank
^
!Type:Bank
D13/10/2026
T-10.00
PShop
^
!Account
NBrokerage
TInvst
^
!Type:Invst
D14/10/2026
NBuy
T-1000.00
^
!Account
NCard
TCCard
^
!Type:CCard
D15/10/2026
T-20.00
PFuel
^
''';
      final all = parseQifStatements(qif, 2);
      expect([for (final s in all) s.institution], ['Current', 'Card']);
      expect(
        [for (final s in all) amounts(s)],
        [
          [-1000],
          [-2000],
        ],
      );
      expect(all.last.isCard, isTrue);
    });

    test('7. all-ambiguous dates stop and ask', () {
      const text = 'Date,Description,Amount\n03/04/2026,A,-1.00\n05/06/2026,B,-2.00\n';
      final rows = parseCsv(text);
      final m = CsvMapping.guess(rows)!;
      expect(m.dateOrderConfirmed, isFalse);
      expect(m.apply(rows, 2).problems.single, contains('day-first or month-first'));
      m
        ..dateOrder = DateOrder.mdy
        ..dateOrderConfirmed = true;
      final st = m.apply(rows, 2);
      expect(st.problems, isEmpty);
      expect([for (final l in st.lines) l.date], ['2026-03-04', '2026-05-06']);

      expect(
        () => parseQifStatements('!Type:Bank\nD03/04/2026\nT-1.00\n^\n', 2),
        throwsA(isA<AmbiguousDatesException>().having((e) => e.sample, 'sample', '03/04/2026')),
      );
      final qif = parseQifStatements('!Type:Bank\nD03/04/2026\nT-1.00\n^\n', 2, order: DateOrder.dmy);
      expect(qif.single.lines.single.date, '2026-04-03');
      // One unambiguous date settles the whole file.
      expect(CsvMapping.guess(parseCsv('$text 13/06/2026,C,-3.00\n'))!.dateOrderConfirmed, isTrue);
    });

    test('8. the delimiter is chosen by most lines, not the last one', () {
      final text = [
        'Statement;for account 1234',
        'Date;Description;Amount',
        '13/10/2026;Shop;-1,50',
        '14/10/2026;Pay;10,00',
        'Generated, on request',
      ].join('\n');
      expect(detectDelimiter(text), ';');
    });

    test('9. spaces around quoted fields do not split them', () {
      expect(parseCsv('13/10/2026, "Shop, Ltd" , "1,234.00"\n'), [
        ['13/10/2026', 'Shop, Ltd', '1,234.00'],
      ]);
      final st = readCsv('Date, Description, Amount\n13/10/2026, "Shop, Ltd", "-1,234.00"\n');
      expect(amounts(st), [-123400]);
    });

    test('10. 2-digit years stay in this century', () {
      expect(parseDate('13/10/45', DateOrder.dmy), '2045-10-13');
      expect(parseDate('13/10/26', DateOrder.dmy), '2026-10-13');
    });

    test('11. PDF amounts: lakh grouping, rupees, European, Dr/Cr', () {
      expect(pdfAmount('1,23,456.78', 2)?.value, 12345678);
      expect(pdfAmount('Rs.1,00,000.00', 2)?.value, 10000000);
      expect(pdfAmount('₹ 2,500.00 Dr', 2), (value: 250000, credit: false));
      expect(pdfAmount('INR 99.50Cr', 2), (value: 9950, credit: true));
      expect(pdfAmount('1.234,56', 2)?.value, 123456);
      expect(pdfAmount('£1,234.56', 2)?.value, 123456);
      expect(pdfAmount('(12.00)', 2)?.credit, isFalse);
      expect(pdfAmount('−12.00', 2)?.credit, isFalse);
      // Not money: dates, codes, bad grouping.
      for (final s in ['01.02.26', '12,34,5.00', '1234', '12-34-56', '1,2345.00']) {
        expect(pdfAmount(s, 2), isNull, reason: s);
      }
    });
  });

  group('gates', () {
    test('a closing balance that the books cannot reach needs the user to confirm', () async {
      final db = await openTestDatabase();
      addTearDown(db.close);
      final ledger = Ledger(await Store.open(db));
      await ledger.seedDefaults('GBP');
      final svc = ImportService(ledger);
      final bank = await ledger.saveAccount(name: 'Bank', subtype: 'current', commodityId: 'GBP');
      String ofx(String rows, String bal, String day) =>
          '<OFX><STMTRS><CURDEF>GBP<BANKTRANLIST>$rows</BANKTRANLIST>'
          '<LEDGERBAL><BALAMT>$bal<DTASOF>$day</LEDGERBAL></STMTRS></OFX>';
      String row(String day, String amt, String id) =>
          '<STMTTRN><DTPOSTED>$day<TRNAMT>$amt<FITID>$id<NAME>X</STMTTRN>';
      // October: opens the account at 100.00 and closes at 90.00.
      await svc.commit(
        await svc.plan(bank, parseOfx(ofx(row('20261013', '-10.00', 'a'), '90.00', '20261013'), 2)),
      );
      // November ties out: 90 - 5 = 85.
      final good = await svc.plan(bank, parseOfx(ofx(row('20261113', '-5.00', 'b'), '85.00', '20261113'), 2));
      expect(good.conflicts, isEmpty);
      // A November file missing a 20.00 payment cannot reach 65.00.
      final bad = await svc.plan(bank, parseOfx(ofx(row('20261113', '-5.00', 'b'), '65.00', '20261113'), 2));
      expect(bad.conflicts.single, allOf(contains('£85.00'), contains('£65.00')));
    });

    test('a running balance that breaks stops the import at that row', () {
      final st = readCsv(
        'Date,Description,Amount,Balance\n'
        '01/10/2026,Open,10.00,110.00\n'
        '02/10/2026,Shop,-5.00,105.00\n'
        '13/10/2026,Shop,-5.00,90.00\n',
      );
      expect(st.problems.single, allOf(contains('2026-10-13'), contains('does not add up')));
    });

    test('a newest-first file with same-day rows is put oldest first by its balances', () {
      final st = readCsv(
        'Date,Description,Amount,Balance\n'
        '14/10/2026,C,-1.00,97.00\n'
        '13/10/2026,B,-1.00,98.00\n'
        '13/10/2026,A,-1.00,99.00\n',
      );
      expect(st.problems, isEmpty);
      expect([for (final l in st.lines) l.payee + l.memo], ['A', 'B', 'C']);
      expect((st.openingBalance, st.closingBalance), (10000, 9700));
      expect(st.verified, isTrue);
    });

    test('a row with a date but an unreadable amount stops the import', () {
      final st = readCsv('Date,Description,Amount\n13/10/2026,Shop,12.3.4\n14/10/2026,Pay,1.00\n');
      expect(st.problems.single, contains('12.3.4'));
    });

    test('total and title rows are skipped, not stopped on', () {
      final st = readCsv('Date,Description,Amount\n13/10/2026,Shop,-1.00\n,Total,-1.00\n');
      expect(st.problems, isEmpty);
      expect(amounts(st), [-100]);
    });
  });

  group('speed', () {
    test('a large statement imports in one batch, stamped for sync, balances exact', () async {
      final db = await openTestDatabase();
      addTearDown(db.close);
      final ledger = Ledger(await Store.open(db));
      await ledger.seedDefaults('GBP');
      final svc = ImportService(ledger);
      final bank = await ledger.saveAccount(name: 'Bank', subtype: 'current', commodityId: 'GBP');
      final b = StringBuffer('Date,Description,Amount,Balance\n');
      var bal = 100000;
      for (var i = 0; i < 3000; i++) {
        final d = DateTime(2026, 1, 13).add(Duration(days: i ~/ 10));
        final amt = (i * 7919 % 9000) - 5000;
        bal += amt;
        b.writeln(
          '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year},'
          'Payee ${i % 97},${(amt / 100).toStringAsFixed(2)},${(bal / 100).toStringAsFixed(2)}',
        );
      }
      final st = readCsv(b.toString());
      expect(st.problems, isEmpty);
      final before = (await db.select(db.outbox).get()).length;
      final r = await svc.commit(await svc.plan(bank, st));
      expect(r.created, 3000);
      expect((await ledger.balances())[bank]!.amount, bal);
      // Every new entry (plus the opening balance) is queued for sync.
      expect((await db.select(db.outbox).get()).length - before, greaterThanOrEqualTo(3001));
    });

    test('a batch with one unbalanced entry saves nothing', () async {
      final db = await openTestDatabase();
      addTearDown(db.close);
      final ledger = Ledger(await Store.open(db));
      await ledger.seedDefaults('GBP');
      final bank = await ledger.saveAccount(name: 'Bank', subtype: 'current', commodityId: 'GBP');
      EntryInput entry(int a, int b) => EntryInput(
        date: '2026-10-13',
        currency: 'GBP',
        postings: [PostingInput.cash(bank, a), PostingInput.cash('cat.groceries', b)],
      );
      await expectLater(ledger.saveEntries([entry(-100, 100), entry(-100, 99)]), throwsA(anything));
      expect(await db.select(db.entries).get(), isEmpty);
    });
  });

  group('encodings', () {
    const text = 'Date,Description,Amount\n13/10/2026,Café £,-1.00\n';
    test('UTF-8, with and without a byte-order mark', () {
      expect(decodeStatement(utf8.encode(text)), text);
      expect(decodeStatement([0xEF, 0xBB, 0xBF, ...utf8.encode(text)]), text);
    });
    test('UTF-16 with a mark, and without one', () {
      List<int> le(String s) => [
        for (final u in s.codeUnits) ...[u & 0xFF, u >> 8],
      ];
      List<int> be(String s) => [
        for (final u in s.codeUnits) ...[u >> 8, u & 0xFF],
      ];
      expect(decodeStatement([0xFF, 0xFE, ...le(text)]), text);
      expect(decodeStatement([0xFE, 0xFF, ...be(text)]), text);
      expect(decodeStatement(le(text)), text);
    });
    test('Windows-1252, including the euro sign', () {
      final bytes = [...latin1.encode('13/10/2026,Caf'), 0xE9, 0x20, 0xA3, 0x20, 0x80, 0x2C, 0x96];
      expect(decodeStatement(bytes), '13/10/2026,Café £ €,–');
    });
  });
}
