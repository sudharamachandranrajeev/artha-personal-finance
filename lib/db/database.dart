import 'package:brahma_core/brahma_core.dart';
import 'package:drift/drift.dart';

import 'tables.dart';

export 'tables.dart';

part 'database.g.dart';

@DriftDatabase(
  tables: [
    Commodities,
    Accounts,
    Entries,
    Postings,
    Prices,
    BalanceChecks,
    Rules,
    Recurrings,
    Planned,
    Budgets,
    Targets,
    Facts,
    Prefs,
    ImportProfiles,
    BridgeMoneySnapshot,
    BridgeWealthSnapshot,
    Receipts,
    Outbox,
    SyncCursors,
    LocalSettings,
  ],
)
class AppDatabase extends _$AppDatabase with SyncedDatabase {
  AppDatabase(super.e);

  /// Opens Artha's encrypted database (see [openEncryptedDatabase]).
  AppDatabase.open(String key) : this(openEncryptedDatabase('artha', key));

  @override
  final syncedTables = const [
    'commodities',
    'accounts',
    'entries',
    'prices',
    'balance_checks',
    'rules',
    'recurrings',
    'planned',
    'budgets',
    'targets',
    'facts',
    'prefs',
    'import_profiles',
    'bridge_money_snapshot',
    'bridge_wealth_snapshot',
    'receipts',
  ];

  /// Entries carry their postings with them.
  @override
  final childRows = const {
    'entries': ChildRows(table: 'postings', parentColumn: 'entry_id', orderBy: 'position'),
  };

  @override
  int get schemaVersion => 6;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      for (final sql in _indexes) {
        await customStatement(sql);
      }
      await customStatement(_receiptsIndex);
    },
    onUpgrade: (m, from, to) async {
      if (from < 2) {
        await m.addColumn(entries, entries.reviewed);
        await m.addColumn(rules, rules.payee);
        await m.createTable(recurrings);
      }
      if (from < 3) await m.createTable(planned);
      if (from < 4) {
        await m.createTable(bridgeMoneySnapshot);
        await m.createTable(bridgeWealthSnapshot);
        // Older versions skipped synced rows for tables they did not have yet;
        // pulling every device's changes again from the start brings them in.
        // Applying a change is idempotent (the newer row wins), so only the
        // download repeats. Version 6 does the same for receipts.
        await customStatement('DELETE FROM sync_cursors');
      }
      if (from < 5) {
        // Covering indexes: balances, reports and checks read postings and
        // entries from the index alone (5-10x faster at 50,000 entries).
        await customStatement('DROP INDEX IF EXISTS postings_account');
        await customStatement('DROP INDEX IF EXISTS postings_entry');
        for (final sql in _indexes) {
          await customStatement(sql);
        }
      }
      if (from < 6) {
        await m.createTable(receipts);
        await customStatement(_receiptsIndex);
        // Receipts other devices added before this one knew the table.
        if (from >= 4) await customStatement('DELETE FROM sync_cursors');
      }
    },
    beforeOpen: (details) async {
      await customStatement('PRAGMA foreign_keys = ON');
    },
  );

  static const _receiptsIndex = 'CREATE INDEX IF NOT EXISTS receipts_entry ON receipts (entry_id)';

  static const _indexes = [
    'CREATE INDEX IF NOT EXISTS postings_account ON postings (account_id, entry_id, amount, value)',
    'CREATE INDEX IF NOT EXISTS postings_entry ON postings (entry_id, account_id, amount, value)',
    'CREATE INDEX IF NOT EXISTS entries_live ON entries (id, deleted, date, currency)',
    'CREATE INDEX IF NOT EXISTS entries_date ON entries (date)',
    'CREATE INDEX IF NOT EXISTS entries_import_ref ON entries (import_ref)',
    'CREATE INDEX IF NOT EXISTS prices_lookup ON prices (commodity_id, quote, date)',
  ];
}
