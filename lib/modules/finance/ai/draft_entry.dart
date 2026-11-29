/// Plain words to a draft transaction: "paid £42.50 at Tesco from Monzo
/// yesterday". The draft only fills the normal entry form; nothing is saved
/// until the user checks it and taps Save, and the form validates it as
/// usual. Fields the provider gets wrong are left empty, not guessed.
library;

import 'package:brahma_core/brahma_core.dart';

import 'ai_provider.dart';

enum DraftKind { spend, income, transfer }

class DraftAccount {
  const DraftAccount(this.id, this.name, this.kind, this.currency);
  final String id;
  final String name;

  /// asset, liability, income or expense.
  final String kind;
  final String currency;
  bool get isMoney => kind == 'asset' || kind == 'liability';
}

class EntryDraft {
  const EntryDraft({
    required this.kind,
    this.accountId,
    this.otherId,
    this.date,
    this.amount,
    this.payee = '',
    this.memo = '',
  });
  final DraftKind kind;

  /// The money account (for a transfer, the one paid from).
  final String? accountId;

  /// The category, or for a transfer the account paid into.
  final String? otherId;
  final String? date;

  /// Positive, as typed into the form ("42.50").
  final String? amount;
  final String payee;
  final String memo;
}

const draftSystem = '''
You turn a short description of one personal money transaction into form fields for the Artha app.
kind is spend (money out to a category), income (money in from a category) or transfer (between two
of the user's own accounts). account_id is the user's account the money left or arrived in; for a
transfer, the one it left. other_id is the category, or for a transfer the account it went to. Use
only ids from the lists, or an empty string when the description does not say. date is yyyy-MM-dd,
worked out from today's date when the description says "yesterday" or a weekday; empty when not said.
amount is a positive decimal number without a currency sign, empty when not said.''';

const draftSchema = <String, Object?>{
  'type': 'object',
  'additionalProperties': false,
  'required': ['kind', 'account_id', 'other_id', 'date', 'amount', 'payee', 'memo'],
  'properties': {
    'kind': {
      'type': 'string',
      'enum': ['spend', 'income', 'transfer'],
    },
    'account_id': {'type': 'string'},
    'other_id': {'type': 'string'},
    'date': {'type': 'string'},
    'amount': {'type': 'string'},
    'payee': {'type': 'string'},
    'memo': {'type': 'string'},
  },
};

String draftBrief(String words, List<DraftAccount> accounts, String today) {
  final b = StringBuffer()
    ..writeln('Today: $today.')
    ..writeln('Accounts and categories (id | name | kind | currency):');
  for (final a in accounts) {
    b.writeln('${a.id} | ${a.name} | ${a.kind} | ${a.currency}');
  }
  b
    ..writeln()
    ..writeln('Description: $words');
  return b.toString().trim();
}

/// Keeps only fields that fit: ids that exist and suit the kind, a real
/// date, a positive amount.
EntryDraft parseDraft(Map<String, Object?> json, List<DraftAccount> accounts) {
  final kind = DraftKind.values.firstWhere((k) => k.name == json['kind'], orElse: () => DraftKind.spend);
  final byId = {for (final a in accounts) a.id: a};
  String text(String key) => (json[key] is String ? json[key] as String : '').trim();

  final account = byId[text('account_id')];
  final other = byId[text('other_id')];
  final otherFits = switch (kind) {
    DraftKind.spend => other?.kind == 'expense',
    DraftKind.income => other?.kind == 'income',
    DraftKind.transfer => (other?.isMoney ?? false) && other!.id != account?.id,
  };
  final date = text('date');
  final amount = text('amount').replaceAll(',', '');
  final validAmount = RegExp(r'^\d+(\.\d+)?$').hasMatch(amount) && double.parse(amount) > 0;
  return EntryDraft(
    kind: kind,
    accountId: (account?.isMoney ?? false) ? account!.id : null,
    otherId: otherFits ? other!.id : null,
    date: isValidIsoDate(date) ? date : null,
    amount: validAmount ? amount : null,
    payee: text('payee'),
    memo: text('memo'),
  );
}

Future<EntryDraft> draftFromWords(AiProvider ai, List<DraftAccount> accounts, String brief) async =>
    parseDraft(await ai.json(system: draftSystem, user: brief, schema: draftSchema), accounts);
