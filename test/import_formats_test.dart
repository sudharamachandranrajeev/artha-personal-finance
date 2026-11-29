// New statement formats: ISO 20022 camt.053, SWIFT MT940, Excel .xlsx,
// OpenDocument .ods, HTML-table exports and zipped OFX. Every file is
// built here from made-up data.
import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:artha/modules/finance/import/camt.dart';
import 'package:artha/modules/finance/import/csv_statement.dart';
import 'package:artha/modules/finance/import/mt940.dart';
import 'package:artha/modules/finance/import/ofx_qif.dart';
import 'package:artha/modules/finance/import/spreadsheet.dart';
import 'package:artha/modules/finance/import/statement.dart';
import 'package:flutter_test/flutter_test.dart';

List<int> amounts(ParsedStatement st) => [for (final l in st.lines) l.amount];

List<int> zipOf(Map<String, String> files) {
  final a = Archive();
  files.forEach((name, text) {
    final data = utf8.encode(text);
    a.addFile(ArchiveFile(name, data.length, data));
  });
  return ZipEncoder().encode(a);
}

ParsedStatement mapped(List<List<String>> rows) => CsvMapping.guess(rows)!.apply(rows, 2);

String camt({String closing = '1170.00', String status = 'BOOK'}) =>
    '''<?xml version="1.0" encoding="UTF-8"?>
<Document xmlns="urn:iso:std:iso:20022:tech:xsd:camt.053.001.02">
<BkToCstmrStmt><Stmt>
  <Id>1</Id>
  <Acct><Id><IBAN>GB00TEST00000012345678</IBAN></Id><Ccy>GBP</Ccy></Acct>
  <Bal><Tp><CdOrPrtry><Cd>OPBD</Cd></CdOrPrtry></Tp><Amt Ccy="GBP">1000.00</Amt><CdtDbtInd>CRDT</CdtDbtInd><Dt><Dt>2026-10-13</Dt></Dt></Bal>
  <Bal><Tp><CdOrPrtry><Cd>CLBD</Cd></CdOrPrtry></Tp><Amt Ccy="GBP">$closing</Amt><CdtDbtInd>CRDT</CdtDbtInd><Dt><Dt>2026-10-15</Dt></Dt></Bal>
  <Ntry><Amt Ccy="GBP">250.00</Amt><CdtDbtInd>CRDT</CdtDbtInd><Sts>BOOK</Sts><BookgDt><Dt>2026-10-13</Dt></BookgDt>
    <AcctSvcrRef>R1</AcctSvcrRef>
    <NtryDtls><TxDtls><RltdPties><Dbtr><Nm>Example Employer</Nm></Dbtr></RltdPties><RmtInf><Ustrd>Salary</Ustrd></RmtInf></TxDtls></NtryDtls></Ntry>
  <Ntry><Amt Ccy="GBP">80.00</Amt><CdtDbtInd>DBIT</CdtDbtInd><Sts>$status</Sts><BookgDt><Dt>2026-10-15</Dt></BookgDt>
    <AcctSvcrRef>R2</AcctSvcrRef>
    <NtryDtls><TxDtls><RltdPties><Cdtr><Nm>Corner Shop</Nm></Cdtr></RltdPties></TxDtls></NtryDtls></Ntry>
  <Ntry><Amt Ccy="GBP">5.00</Amt><CdtDbtInd>DBIT</CdtDbtInd><Sts><Cd>PDNG</Cd></Sts><BookgDt><Dt>2026-10-15</Dt></BookgDt></Ntry>
</Stmt></BkToCstmrStmt></Document>''';

const mt940 = '''{1:F01TESTGB00AXXX0000000000}{2:I940TESTGB00XXXXN}{4:
:20:STMT1
:25:12345678
:28C:1/1
:60F:C261013GBP1000,00
:61:2610131013C250,00NTRFNONREF//B1
:86:Salary Example Employer
:61:2610141014D80,5NMSCNONREF//B2
:86:Card Corner
Shop London
:61:261015RC10,00NTRFREF3
:62F:C261015GBP1159,50
-}
{4:
:20:STMT2
:25:87654321
:60F:D261013GBP20,00
:61:261014C20,00NTRFNONREF
:62F:C261014GBP0,00
-}''';

void main() {
  group('camt.053', () {
    test('reads booked entries, skips pending, ties out balances', () {
      expect(looksLikeCamt(camt()), isTrue);
      final st = parseCamt(camt(), 2).single;
      expect(amounts(st), [25000, -8000]);
      expect([for (final l in st.lines) l.payee], ['Example Employer', 'Corner Shop']);
      expect(st.lines.first.memo, 'Salary');
      expect(st.accountNumber, 'GB00TEST00000012345678');
      expect((st.openingBalance, st.openingDate, st.closingBalance), (100000, '2026-10-12', 117000));
      expect(st.verified, isTrue);
      expect(st.warnings.single, contains('1 pending entry'));
    });

    test('a closing balance that does not tie out stops it', () {
      final st = parseCamt(camt(closing: '1171.00'), 2).single;
      expect(st.problems.single, contains('do not add up'));
    });

    test('a damaged file is refused plainly', () {
      expect(() => parseCamt('<Document><BkToCstmrStmt>', 2), throwsA(isA<StatementFormatException>()));
    });
  });

  group('MT940', () {
    test('each message is its own statement; signs, reversals, balances', () {
      expect(looksLikeMt940(mt940), isTrue);
      final all = parseMt940(mt940, 2);
      expect([for (final s in all) s.accountNumber], ['12345678', '87654321']);
      final first = all.first;
      // RC reverses a credit: money out.
      expect(amounts(first), [25000, -8050, -1000]);
      expect(first.lines[1].memo, 'Card Corner Shop London');
      expect(first.lines[0].ref, 'B1');
      expect((first.openingBalance, first.closingBalance, first.closingDate), (100000, 115950, '2026-10-15'));
      expect(first.verified, isTrue);
      // A debit opening balance is negative.
      expect(all.last.openingBalance, -2000);
      expect(all.last.verified, isTrue);
    });

    test('a missing line breaks the tie-out', () {
      final broken = mt940.replaceFirst(':62F:C261015GBP1159,50', ':62F:C261015GBP1169,50');
      expect(parseMt940(broken, 2).first.problems.single, contains('do not add up'));
    });
  });

  group('spreadsheets', () {
    test('xlsx: shared strings, date styles, float noise, gaps', () {
      final bytes = zipOf({
        'xl/workbook.xml':
            '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
            'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
            '<sheets><sheet name="Statement" sheetId="1" r:id="rId1"/></sheets></workbook>',
        'xl/_rels/workbook.xml.rels':
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" Target="worksheets/data.xml" Type="x"/></Relationships>',
        'xl/sharedStrings.xml':
            '<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
            '<si><t>Date</t></si><si><t>Description</t></si><si><t>Amount</t></si>'
            '<si><r><t>Corner </t></r><r><t>Shop</t></r></si><si><t>Pay</t></si></sst>',
        'xl/styles.xml':
            '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
            '<numFmts><numFmt numFmtId="164" formatCode="dd/mm/yyyy;@"/></numFmts>'
            '<cellXfs><xf numFmtId="0"/><xf numFmtId="164"/><xf numFmtId="4"/></cellXfs></styleSheet>',
        'xl/worksheets/data.xml':
            '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>'
            '<row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c><c r="D1" t="s"><v>2</v></c></row>'
            // 46308 is 13 Oct 2026 in Excel's 1900 system.
            '<row r="2"><c r="A2" s="1"><v>46308</v></c><c r="B2" t="s"><v>3</v></c>'
            '<c r="D2" s="2"><v>-0.30000000000000004</v></c></row>'
            '<row r="3"><c r="A3" s="1"><v>46309</v></c><c r="B3" t="inlineStr"><is><t>Pay</t></is></c>'
            '<c r="D3"><v>1500</v></c></row>'
            '</sheetData></worksheet>',
      });
      expect(isZip(bytes), isTrue);
      final rows = (readZip(bytes) as SheetRows).rows;
      expect(rows[1], ['2026-10-13', 'Corner Shop', '', '-0.3']);
      final st = mapped(rows);
      expect(amounts(st), [-30, 150000]);
      expect([for (final l in st.lines) l.date], ['2026-10-13', '2026-10-14']);
    });

    test('ods: typed cells and repeated columns', () {
      const ns =
          'xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" '
          'xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" '
          'xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"';
      final bytes = zipOf({
        'mimetype': 'application/vnd.oasis.opendocument.spreadsheet',
        'content.xml':
            '<office:document-content $ns><office:body><office:spreadsheet><table:table>'
            '<table:table-row><table:table-cell><text:p>Date</text:p></table:table-cell>'
            '<table:table-cell><text:p>Description</text:p></table:table-cell>'
            '<table:table-cell><text:p>Amount</text:p></table:table-cell>'
            '<table:table-cell table:number-columns-repeated="1000"/></table:table-row>'
            '<table:table-row><table:table-cell office:value-type="date" office:date-value="2026-10-13">'
            '<text:p>13/10/26</text:p></table:table-cell><table:table-cell><text:p>Shop</text:p></table:table-cell>'
            '<table:table-cell office:value-type="currency" office:value="-12.5"><text:p>-£12.50</text:p>'
            '</table:table-cell></table:table-row>'
            '</table:table></office:spreadsheet></office:body></office:document-content>',
      });
      final rows = (readZip(bytes) as SheetRows).rows;
      expect(rows, [
        ['Date', 'Description', 'Amount'],
        ['2026-10-13', 'Shop', '-12.5'],
      ]);
      expect(amounts(mapped(rows)), [-1250]);
    });

    test('an HTML ".xls" export: biggest table, entities, tags', () {
      const html =
          '<html><body><table><tr><td>Logo</td></tr></table>'
          '<table><tr><th>Date</th><th>Details</th><th>Amount</th></tr>'
          '<tr><td>13/10/2026</td><td><b>Fish &amp; Chips</b></td><td>&pound;-8.20</td></tr>'
          '<tr><td>14/10/2026</td><td>Pay&nbsp;day</td><td>100.00</td></tr></table></body></html>';
      expect(looksLikeHtmlTable(html), isTrue);
      final rows = htmlTableRows(html);
      expect(rows[1], ['13/10/2026', 'Fish & Chips', '£-8.20']);
      final st = mapped(rows);
      expect(amounts(st), [-820, 10000]);
      expect(st.lines.first.memo, 'Fish & Chips');
    });

    test('HTML without closing row and cell tags, and a hostile page, are handled', () {
      const loose =
          '<TABLE><TR><TD>Date<TD>Details<TD>Amount'
          '<TR><TD>13/10/2026<TD>Shop<TD>-1.00</TABLE>';
      expect(htmlTableRows(loose), [
        ['Date', 'Details', 'Amount'],
        ['13/10/2026', 'Shop', '-1.00'],
      ]);
      final sw = Stopwatch()..start();
      expect(() => htmlTableRows('<table><tr' * 200000), throwsA(isA<StatementFormatException>()));
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('a zipped OFX is unpacked; old .xls is recognised', () {
      const ofx =
          '<OFX><STMTRS><CURDEF>GBP<BANKTRANLIST><STMTTRN><DTPOSTED>20261013<TRNAMT>-1.00<FITID>z1'
          '</STMTTRN></BANKTRANLIST></STMTRS></OFX>';
      final content = readZip(zipOf({'statement.ofx': ofx})) as ZippedText;
      expect(content.name, 'statement.ofx');
      expect(amounts(parseOfx(content.text, 2)), [-100]);
      expect(isLegacyOffice([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]), isTrue);
      expect(
        () => readZip(zipOf({'a.ofx': ofx, 'b.ofx': ofx})),
        throwsA(predicate((e) => '$e'.contains('2 statements'))),
      );
    });
  });
}
