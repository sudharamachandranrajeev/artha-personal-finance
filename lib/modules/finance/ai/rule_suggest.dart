/// AI rule suggestions from how the user already files things.
///
/// The provider sees payee/memo texts the user has filed (and that no rule
/// covers yet) and proposes "text contains X → category" rules. Every
/// proposal is then checked against the real history here: it must match at
/// least [ruleMinEntries] filed entries and almost all of them must already
/// be in that category. A rule that would have filed past entries wrongly
/// never reaches the user.
library;

import 'package:drift/drift.dart' show Variable;

import '../domain/ledger.dart';
import '../insights/categorizer.dart' show CategoryRule;
import 'ai_provider.dart';
import 'categorise.dart' show CategoryOption;

/// Filed entries sharing one payee/memo text.
class FiledGroup {
  const FiledGroup(this.text, this.categoryId, this.count);

  /// Payee and memo joined the way rules see them.
  final String text;
  final String categoryId;
  final int count;
}

const ruleMinEntries = 2;
const ruleAgreement = 0.9;
const ruleBriefGroups = 120;

/// Reviewed one-account, one-category entries, grouped by text and category.
Future<List<FiledGroup>> filedGroups(Ledger ledger) async {
  final rows = await ledger.db
      .customSelect(
        'SELECT e.payee, e.memo, c.account_id AS cat, COUNT(*) AS n '
        'FROM entries e JOIN postings c ON c.entry_id = e.id JOIN accounts a ON a.id = c.account_id '
        "WHERE e.deleted = 0 AND e.reviewed = 1 AND a.kind IN ('income', 'expense') AND c.account_id != ? "
        'AND (SELECT COUNT(*) FROM postings q WHERE q.entry_id = e.id) = 2 '
        'GROUP BY e.payee, e.memo, c.account_id ORDER BY n DESC',
        variables: [const Variable(uncategorizedId)],
        readsFrom: {ledger.db.entries, ledger.db.postings, ledger.db.accounts},
      )
      .get();
  return [
    for (final r in rows)
      FiledGroup(
        [r.read<String>('payee'), r.read<String>('memo')].where((s) => s.isNotEmpty).join(' · '),
        r.read<String>('cat'),
        r.read<int>('n'),
      ),
  ];
}

const ruleSystem = '''
You suggest filing rules for the Artha money app. A rule says: when a transaction's text contains
pattern (any case), file it into category_id. Choose a pattern short enough to catch future variants
(drop store numbers, dates and card digits, e.g. "TESCO" not "TESCO STORES 2041") but specific enough
not to catch other merchants. Only suggest a rule when the examples show the user consistently files
that text into one category. payee is a clean merchant name to show instead of the bank's text, or an
empty string. Use only category ids from the list. Give a reason of at most eight words.''';

const ruleSchema = <String, Object?>{
  'type': 'object',
  'additionalProperties': false,
  'required': ['items'],
  'properties': {
    'items': {
      'type': 'array',
      'items': {
        'type': 'object',
        'additionalProperties': false,
        'required': ['pattern', 'category_id', 'payee', 'reason'],
        'properties': {
          'pattern': {'type': 'string'},
          'category_id': {'type': 'string'},
          'payee': {'type': 'string'},
          'reason': {'type': 'string'},
        },
      },
    },
  },
};

/// Groups no existing categorising rule covers, most common first.
List<FiledGroup> uncovered(List<FiledGroup> groups, List<CategoryRule> rules) => [
  for (final g in groups)
    if (!rules.any((r) => r.categoryId.isNotEmpty && r.matches(g.text))) g,
];

String ruleBrief(List<FiledGroup> groups, List<CategoryOption> categories) {
  final b = StringBuffer()..writeln('Categories (id | name | kind):');
  for (final c in categories) {
    b.writeln('${c.id} | ${c.name} | ${c.kind}');
  }
  b
    ..writeln()
    ..writeln('How the user filed past transactions (text | category id | times):');
  for (final g in groups.take(ruleBriefGroups)) {
    b.writeln('${g.text} | ${g.categoryId} | ${g.count}');
  }
  return b.toString().trim();
}

class RuleAdvice {
  const RuleAdvice(this.pattern, this.categoryId, this.payee, this.reason, this.matched);
  final String pattern;
  final String categoryId;

  /// Null when the rule does not rename.
  final String? payee;
  final String reason;

  /// Past filed entries the pattern matches; all but a few are already in
  /// [categoryId].
  final int matched;
}

/// Keeps proposals the history backs. [groups] is every filed group (not only
/// the ones sent), so a pattern that also catches differently filed entries
/// is caught.
List<RuleAdvice> parseRuleAdvice(
  Map<String, Object?> json,
  List<FiledGroup> groups,
  List<CategoryOption> categories,
  List<CategoryRule> rules,
) {
  final known = {for (final c in categories) c.id};
  final taken = {for (final r in rules) r.pattern.toLowerCase()};
  final out = <RuleAdvice>[];
  for (final a in (json['items'] as List?) ?? const []) {
    if (a case {
      'pattern': final String p,
      'category_id': final String c,
      'payee': final String payee,
      'reason': final String why,
    }) {
      final pattern = p.trim();
      if (pattern.length < 2 || !known.contains(c) || !taken.add(pattern.toLowerCase())) continue;
      final probe = CategoryRule(pattern, c);
      var all = 0, agree = 0;
      for (final g in groups) {
        if (!probe.matches(g.text)) continue;
        all += g.count;
        if (g.categoryId == c) agree += g.count;
      }
      if (agree < ruleMinEntries || agree < all * ruleAgreement) continue;
      final name = payee.trim();
      out.add(RuleAdvice(pattern, c, name.isEmpty ? null : name, why, all));
    }
  }
  return out;
}

Future<List<RuleAdvice>> suggestRules(
  AiProvider ai,
  String brief,
  List<FiledGroup> groups,
  List<CategoryOption> categories,
  List<CategoryRule> rules,
) async => parseRuleAdvice(
  await ai.json(system: ruleSystem, user: brief, schema: ruleSchema),
  groups,
  categories,
  rules,
);

/// Adds the chosen rules at the end of the list; undo removes them again.
Future<({int added, Future<void> Function() undo})> applyRuleAdvice(
  Ledger ledger,
  List<RuleAdvice> chosen,
) async {
  final ids = <String>[];
  for (final a in chosen) {
    ids.add(await ledger.saveRule(pattern: a.pattern, accountId: a.categoryId, payee: a.payee));
  }
  Future<void> undo() async {
    for (final id in ids) {
      await ledger.deleteRule(id);
    }
  }

  return (added: ids.length, undo: undo);
}
