// The receipts card in the transaction screen.
import 'package:artha/db/database.dart';
import 'package:artha/modules/finance/domain/accounting.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_harness.dart';

void main() {
  testWidgets('a receipt kept on another device says where it is', (tester) async {
    final app = AppHarness(tester)..desktop();
    late String id;
    await app.open(
      seed: (ledger) async {
        await ledger.setUp('GBP');
        final bank = await ledger.saveAccount(name: 'Bank', subtype: 'current', commodityId: 'GBP');
        id = await ledger.saveEntry(
          simpleEntry(
            date: '2026-10-01',
            currency: 'GBP',
            accountId: bank,
            categoryId: 'cat.groceries',
            amount: 1250,
            payee: 'TESCO',
          ),
        );
        final db = ledger.store.db as AppDatabase;
        await ledger.store.save(
          db.receipts,
          ReceiptRow(
            id: 'r1',
            hlc: '',
            deleted: false,
            entryId: id,
            deviceId: 'phone',
            deviceName: 'Pixel 9',
            fileName: 'till.jpg',
            mime: 'image/jpeg',
            size: 5000,
            sha256: '',
            added: '2026-10-01',
          ),
          'r1',
        );
      },
    );
    await app.run();
    await app.go('Transactions');
    await app.tapText('TESCO');
    expect(find.text('Receipts'), findsOneWidget);
    expect(find.text('Saved on Pixel 9'), findsOneWidget);
    await app.tapText('till.jpg');
    expect(find.textContaining('Saved on Pixel 9. Receipts stay on the device'), findsOneWidget);
    await app.tapText('OK');
    expect(tester.takeException(), isNull);
    await app.close();
  });
}
