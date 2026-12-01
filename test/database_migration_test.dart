// Upgrading the local database keeps data and sync position, and adds the
// covering indexes the reports rely on for speed.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

Future<Map<String, String>> indexes(dynamic db) async {
  final rows = await db
      .customSelect("SELECT name, sql FROM sqlite_master WHERE type = 'index' AND sql IS NOT NULL")
      .get();
  return {for (final r in rows) r.read<String>('name'): r.read<String>('sql')};
}

void main() {
  test('version 4 upgrade: covering indexes and the receipts table added', () async {
    final file = File('${(await Directory.systemTemp.createTemp('artha')).path}/t.db');
    // A fresh database, turned back into a version 4 one with the old indexes.
    var db = await openTestDatabase(file: file);
    await db.customStatement('DROP INDEX postings_account');
    await db.customStatement('DROP INDEX postings_entry');
    await db.customStatement('DROP INDEX entries_live');
    await db.customStatement('CREATE INDEX postings_account ON postings (account_id)');
    await db.customStatement('CREATE INDEX postings_entry ON postings (entry_id)');
    await db.customStatement('DROP TABLE receipts');
    await db.customStatement('PRAGMA user_version = 4');
    await db.close();

    db = await openTestDatabase(file: file);
    addTearDown(db.close);
    final ix = await indexes(db);
    expect(ix['postings_account'], contains('account_id, entry_id, amount, value'));
    expect(ix['postings_entry'], contains('entry_id, account_id, amount, value'));
    expect(ix['entries_live'], contains('id, deleted, date, currency'));
    expect(ix['receipts_entry'], contains('entry_id'));
  });

  test('version 5 to 6: receipts table added, sync pulled again for it', () async {
    final file = File('${(await Directory.systemTemp.createTemp('artha')).path}/t.db');
    var db = await openTestDatabase(file: file);
    await db.customStatement('DROP TABLE receipts');
    await db.customStatement("INSERT INTO sync_cursors (device_id, seq) VALUES ('other-device', 42)");
    await db.customStatement('PRAGMA user_version = 5');
    await db.close();

    db = await openTestDatabase(file: file);
    addTearDown(db.close);
    expect((await indexes(db))['receipts_entry'], contains('entry_id'));
    final cursors = await db.customSelect('SELECT seq FROM sync_cursors').get();
    expect(cursors, isEmpty, reason: 'receipts other devices sent before the upgrade must come again');
  });

  test('a new database has the covering indexes', () async {
    final db = await openTestDatabase();
    addTearDown(db.close);
    final ix = await indexes(db);
    expect(ix.keys, containsAll(['postings_account', 'postings_entry', 'entries_live', 'entries_date']));
  });
}
