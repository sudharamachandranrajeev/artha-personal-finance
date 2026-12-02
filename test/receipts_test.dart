// Receipts: the file stays encrypted on the device that added it; the
// synced row tells other devices where it is.
import 'dart:io';
import 'dart:typed_data';

import 'package:artha/app/session.dart';
import 'package:artha/modules/finance/domain/accounting.dart';
import 'package:artha/modules/finance/domain/ledger.dart';
import 'package:artha/modules/finance/domain/receipts.dart';
import 'package:brahma_core/brahma_core.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

void main() {
  late Directory dir;
  late Store store;
  late Ledger ledger;
  late ReceiptStore receipts;
  late String entry;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('artha-rc');
    store = await Store.open(await openTestDatabase());
    ledger = Ledger(store);
    await ledger.setUp('GBP');
    final bank = await ledger.saveAccount(name: 'Bank', subtype: 'current', commodityId: 'GBP');
    entry = await ledger.saveEntry(
      simpleEntry(
        date: '2026-10-01',
        currency: 'GBP',
        accountId: bank,
        categoryId: 'cat.groceries',
        amount: 1250,
      ),
    );
    receipts = ReceiptStore(
      store,
      KeyVault(MemorySecretStore(), arthaIdentity),
      deviceName: 'Pixel 9',
      dir: dir,
    );
  });
  tearDown(() async {
    await store.db.close();
    await dir.delete(recursive: true);
  });

  final photo = Uint8List.fromList(List.generate(5000, (i) => i * 7 % 256));

  test('attach encrypts on disk and opens back exactly', () async {
    final r = await receipts.attach(entry, 'till.jpg', photo);
    expect(r.mime, 'image/jpeg');
    expect(r.size, 5000);
    expect(r.deviceName, 'Pixel 9');
    final onDisk = File('${dir.path}/${r.id}.bin').readAsBytesSync();
    expect(onDisk.length, greaterThan(photo.length), reason: 'nonce and MAC added');
    expect(_contains(onDisk, photo.sublist(0, 64)), isFalse, reason: 'not stored in clear');
    expect(await receipts.open(r), photo);
    expect((await receipts.forEntry(entry)).single.id, r.id);
  });

  test('another device sees where the receipt is but cannot open it', () async {
    final r = await receipts.attach(entry, 'till.pdf', photo);
    final elsewhere = r.copyWith(deviceId: 'other-device');
    expect(receipts.here(elsewhere), isFalse);
    expect(ReceiptStore.whereIs(elsewhere), contains('Saved on Pixel 9'));
    expect(
      () => receipts.open(elsewhere),
      throwsA(isA<ReceiptException>().having((e) => e.message, 'm', contains('Pixel 9'))),
    );
  });

  test('a tampered file is refused, not shown', () async {
    final r = await receipts.attach(entry, 'till.png', photo);
    final f = File('${dir.path}/${r.id}.bin');
    final bytes = f.readAsBytesSync()..[40] ^= 1;
    f.writeAsBytesSync(bytes);
    expect(() => receipts.open(r), throwsA(isA<ReceiptException>()));
  });

  test('wrong types and oversize files are refused', () async {
    expect(() => receipts.attach(entry, 'virus.exe', photo), throwsA(isA<ReceiptException>()));
    expect(
      () => receipts.attach(entry, 'huge.pdf', Uint8List(maxReceiptBytes + 1)),
      throwsA(isA<ReceiptException>()),
    );
    expect(dir.listSync(), isEmpty);
  });

  test('a synced record cannot name a file outside the receipts folder', () async {
    final a = await receipts.attach(entry, 'a.jpg', photo);
    final bad = a.copyWith(id: '../../outside');
    expect(() => receipts.open(bad), throwsA(isA<ReceiptException>()));
    expect(() => receipts.remove(bad), throwsA(isA<ReceiptException>()));
  });

  test('remove and sweep delete the files', () async {
    final a = await receipts.attach(entry, 'a.jpg', photo);
    final b = await receipts.attach(entry, 'b.jpg', photo);
    await receipts.remove(a);
    expect(File('${dir.path}/${a.id}.bin').existsSync(), isFalse);
    expect(await receipts.forEntry(entry), [isA<Object>()]);
    // The entry is deleted on another device: its receipt file goes at the next sweep.
    await ledger.deleteEntry(entry);
    final stray = File('${dir.path}/restored-from-backup.bin')..writeAsBytesSync([1, 2, 3]);
    expect(await receipts.sweep(), 0, reason: 'kept a while, in case the entry comes back');
    expect(File('${dir.path}/${b.id}.bin').existsSync(), isTrue);
    expect(await receipts.sweep(now: DateTime.now().add(const Duration(days: 31))), 1);
    expect(File('${dir.path}/${b.id}.bin').existsSync(), isFalse);
    expect(stray.existsSync(), isTrue, reason: 'a file the books do not mention is never deleted');
  });
}

bool _contains(List<int> hay, List<int> needle) {
  for (var i = 0; i + needle.length <= hay.length; i++) {
    var ok = true;
    for (var j = 0; j < needle.length && ok; j++) {
      ok = hay[i + j] == needle[j];
    }
    if (ok) return true;
  }
  return false;
}
