// Files dropped on the window or shared from another app reach Import
// without the picker, and oversized ones are refused before reading.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:artha/modules/finance/import/statement.dart';
import 'package:artha/modules/finance/ui/import_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_harness.dart';

void main() {
  test('readIncoming reads files and refuses ones over 20 MB', () async {
    final dir = await Directory.systemTemp.createTemp('artha-in');
    addTearDown(() => dir.delete(recursive: true));
    final small = File('${dir.path}/oct.csv')..writeAsStringSync('Date,Amount\n');
    final big = File('${dir.path}/big.pdf')..writeAsBytesSync(Uint8List(20 * 1024 * 1024 + 1));
    final read = await readIncoming([(name: 'oct.csv', path: small.path)]);
    expect(read.single.name, 'oct.csv');
    expect(utf8.decode(read.single.bytes), 'Date,Amount\n');
    expect(
      () => readIncoming([(name: 'big.pdf', path: big.path)]),
      throwsA(isA<StatementFormatException>().having((e) => e.message, 'm', contains('20 MB'))),
    );
  });

  testWidgets('Import opens with a shared or dropped file already loaded', (tester) async {
    final app = AppHarness(tester)..desktop();
    await app.open(
      seed: (ledger) async {
        await ledger.setUp('GBP');
        await ledger.saveAccount(name: 'Monzo', subtype: 'current', commodityId: 'GBP');
      },
    );
    await app.run();
    final csv = utf8.encode('Date,Description,Amount\n01/10/2026,TESCO,-12.50\n02/10/2026,PAY,1000.00\n');
    Navigator.of(tester.element(find.byType(NavigationRail))).push(
      MaterialPageRoute<void>(
        builder: (_) => ImportPage(incoming: [(name: 'shared.csv', bytes: Uint8List.fromList(csv))]),
      ),
    );
    await app.settle();
    expect(find.text('shared.csv'), findsOneWidget);
    expect(find.textContaining('drop files on this window'), findsNothing, reason: 'a file is loaded');
    expect(tester.takeException(), isNull);
    await app.close();
  });
}
