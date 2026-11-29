/// AI category suggestions for entries waiting in the review queue.
///
/// Only simple two-line entries (one money account, one category) are
/// offered, the same ones [Ledger.recategorise] can change. The user picks
/// which suggestions to apply; applying returns an undo that puts every
/// entry back in its old category and back in the review queue.
library;

import 'package:drift/drift.dart' show Variable;

import '../domain/ledger.dart';
import 'ai_provider.dart';

class ReviewItem {
  const ReviewItem(
    this.entryId,
    this.date,
    this.payee,
    this.memo,
    this.amount,
    this.currency,
    this.categoryId,
  );
  final String entryId;
  final String date;
  final String payee;
  final String memo;

  /// Money out negative, money in positive, in [currency] minor units.
  final int amount;
  final String currency;
  final String categoryId;
}

class CategoryOption {
  const CategoryOption(this.id, this.name, this.kind);
  final String id;
  final String name;

  /// income or expense.
  final String kind;
}

/// At most this many entries per request, newest first.
const categoriseBatch = 60;

/// Review-queue entries that are one money account against one category.
Future<List<ReviewItem>> reviewItems(Ledger ledger, {int limit = categoriseBatch}) async {
  final rows = await ledger.db
      .customSelect(
        'SELECT e.id, e.date, e.payee, e.memo, e.currency, c.account_id AS cat, c.value AS v '
        'FROM entries e JOIN postings c ON c.entry_id = e.id JOIN accounts a ON a.id = c.account_id '
        "WHERE e.deleted = 0 AND e.reviewed = 0 AND a.kind IN ('income', 'expense') "
        'AND (SELECT COUNT(*) FROM postings q WHERE q.entry_id = e.id) = 2 '
        'AND (SELECT COUNT(*) FROM postings q JOIN accounts b ON b.id = q.account_id '
        "     WHERE q.entry_id = e.id AND b.kind IN ('income', 'expense')) = 1 "
        'ORDER BY e.date DESC LIMIT ?',
        variables: [Variable(limit)],
        readsFrom: {ledger.db.entries, ledger.db.postings, ledger.db.accounts},
      )
      .get();
  return [
    for (final r in rows)
      ReviewItem(
        r.read<String>('id'),
        r.read<String>('date'),
        r.read<String>('payee'),
        r.read<String>('memo'),
        // The category leg is the mirror of the money leg.
        -r.read<int>('v'),
        r.read<String>('currency'),
        r.read<String>('cat'),
      ),
  ];
}

const categoriseSystem = '''
You file personal bank transactions into categories inside the Artha app. For each transaction,
pick the single best category id from the list given, or leave it out when you cannot tell.
Money out (negative) goes to an expense category, money in (positive) to an income category.
Use only ids from the list. Give a reason of at most eight words.''';

const categoriseSchema = <String, Object?>{
  'type': 'object',
  'additionalProperties': false,
  'required': ['items'],
  'properties': {
    'items': {
      'type': 'array',
      'items': {
        'type': 'object',
        'additionalProperties': false,
        'required': ['entry_id', 'category_id', 'reason'],
        'properties': {
          'entry_id': {'type': 'string'},
          'category_id': {'type': 'string'},
          'reason': {'type': 'string'},
        },
      },
    },
  },
};

/// The text sent: categories, then one transaction per line.
String categoriseBrief(List<ReviewItem> items, List<CategoryOption> categories) {
  final b = StringBuffer()..writeln('Categories (id | name | kind):');
  for (final c in categories) {
    b.writeln('${c.id} | ${c.name} | ${c.kind}');
  }
  b
    ..writeln()
    ..writeln('Transactions (entry id | date | payee | memo | amount in minor units | currency):');
  for (final i in items) {
    b.writeln('${i.entryId} | ${i.date} | ${i.payee} | ${i.memo} | ${i.amount} | ${i.currency}');
  }
  return b.toString().trim();
}

class CategoryAdvice {
  const CategoryAdvice(this.item, this.categoryId, this.reason);
  final ReviewItem item;
  final String categoryId;
  final String reason;
}

/// Keeps advice for known entries, known categories of the right direction,
/// and only where it changes something.
List<CategoryAdvice> parseCategoryAdvice(
  Map<String, Object?> json,
  List<ReviewItem> items,
  List<CategoryOption> categories,
) {
  final byId = {for (final i in items) i.entryId: i};
  final kinds = {for (final c in categories) c.id: c.kind};
  final out = <CategoryAdvice>[];
  final seen = <String>{};
  for (final a in (json['items'] as List?) ?? const []) {
    if (a case {'entry_id': final String e, 'category_id': final String c, 'reason': final String why}) {
      final item = byId[e];
      final kind = kinds[c];
      if (item == null || kind == null || !seen.add(e) || item.categoryId == c) continue;
      if ((item.amount < 0) != (kind == 'expense')) continue;
      out.add(CategoryAdvice(item, c, why));
    }
  }
  return out;
}

Future<List<CategoryAdvice>> suggestCategories(
  AiProvider ai,
  List<ReviewItem> items,
  List<CategoryOption> categories,
  String brief,
) async {
  final json = await ai.json(system: categoriseSystem, user: brief, schema: categoriseSchema);
  return parseCategoryAdvice(json, items, categories);
}

/// Files the chosen entries and returns how many changed plus an undo.
Future<({int changed, Future<void> Function() undo})> applyCategoryAdvice(
  Ledger ledger,
  List<CategoryAdvice> chosen,
) async {
  final byCategory = <String, List<String>>{};
  for (final a in chosen) {
    (byCategory[a.categoryId] ??= []).add(a.item.entryId);
  }
  var changed = 0;
  for (final MapEntry(key: cat, value: ids) in byCategory.entries) {
    changed += await ledger.recategorise(ids, cat);
  }
  Future<void> undo() async {
    final back = <String, List<String>>{};
    for (final a in chosen) {
      (back[a.item.categoryId] ??= []).add(a.item.entryId);
    }
    for (final MapEntry(key: cat, value: ids) in back.entries) {
      await ledger.recategorise(ids, cat);
    }
    await ledger.setReviewed([for (final a in chosen) a.item.entryId], reviewed: false);
  }

  return (changed: changed, undo: undo);
}
