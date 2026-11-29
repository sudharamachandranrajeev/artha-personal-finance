/// A record of AI use on this device: when, which provider, which
/// feature, whether it answered, and how many suggestions were applied.
///
/// It never holds the text sent or the answer, only counts, so it adds no
/// private detail to the device. It is a local setting: not synced, and
/// capped at [aiLogLimit] entries.
library;

import 'dart:convert';

import 'package:brahma_core/brahma_core.dart' show SyncedDatabase;

import 'ai_provider.dart';
import 'books_check.dart' show booksSystem;
import 'categorise.dart' show categoriseSystem;
import 'csv_map.dart' show csvMapSystem;
import 'draft_entry.dart' show draftSystem;
import 'rule_suggest.dart' show ruleSystem;

const aiLogSetting = 'ai.log';
const aiLogLimit = 200;

enum AiOutcome { answered, failed, applied }

class AiLogEntry {
  const AiLogEntry({
    required this.at,
    required this.feature,
    required this.provider,
    required this.outcome,
    this.count = 0,
    this.note = '',
  });
  final DateTime at;
  final String feature;
  final String provider;
  final AiOutcome outcome;

  /// Suggestions in the answer, or how many were applied.
  final int count;

  /// The error, for a failed ask.
  final String note;

  Map<String, Object?> toJson() => {
    'at': at.toUtc().toIso8601String(),
    'feature': feature,
    'provider': provider,
    'outcome': outcome.name,
    if (count != 0) 'count': count,
    if (note.isNotEmpty) 'note': note,
  };

  static AiLogEntry? fromJson(Object? j) => switch (j) {
    {
      'at': final String at,
      'feature': final String f,
      'provider': final String p,
      'outcome': final String o,
    } =>
      AiLogEntry(
        at: DateTime.tryParse(at)?.toLocal() ?? DateTime(2000),
        feature: f,
        provider: p,
        outcome: AiOutcome.values.asNameMap()[o] ?? AiOutcome.answered,
        count: (j['count'] as num?)?.toInt() ?? 0,
        note: j['note'] as String? ?? '',
      ),
    _ => null,
  };
}

/// Newest first.
Future<List<AiLogEntry>> readAiLog(SyncedDatabase db) async {
  final raw = await db.localSetting(aiLogSetting);
  if (raw == null || raw.isEmpty) return const [];
  try {
    return [for (final j in (jsonDecode(raw) as List).reversed) ?AiLogEntry.fromJson(j)];
  } on Object {
    return const [];
  }
}

Future<void> addAiLog(SyncedDatabase db, AiLogEntry entry) async {
  final kept = (await readAiLog(db)).reversed.toList()..add(entry);
  final start = kept.length > aiLogLimit ? kept.length - aiLogLimit : 0;
  await db.setLocalSetting(aiLogSetting, jsonEncode([for (final e in kept.skip(start)) e.toJson()]));
}

Future<void> clearAiLog(SyncedDatabase db) => db.setLocalSetting(aiLogSetting, '');

/// The feature a request belongs to, from its instructions.
String aiFeature(String system) => switch (system) {
  booksSystem => 'Check my books',
  categoriseSystem => 'Suggest categories',
  ruleSystem => 'Suggest rules',
  draftSystem => 'Add from words',
  csvMapSystem => 'Read CSV columns',
  _ => 'Other',
};

/// How many suggestions an answer holds: the length of its first list.
int suggestionCount(Map<String, Object?> answer) {
  for (final v in answer.values) {
    if (v is List) return v.length;
  }
  return 1;
}

/// Wraps [inner] so every ask is written to the log. Logging never stops
/// an answer from reaching the user.
class LoggedAiProvider implements AiProvider {
  LoggedAiProvider(this.inner, this.db);
  final AiProvider inner;
  final SyncedDatabase db;

  @override
  String get label => inner.label;
  @override
  bool get needsApproval => inner.needsApproval;
  @override
  String get sendNote => inner.sendNote;

  Future<void> _log(AiLogEntry e) async {
    try {
      await addAiLog(db, e);
    } on Object {
      // A full or locked database must not block AI help.
    }
  }

  @override
  Future<Map<String, Object?>> json({
    required String system,
    required String user,
    required Map<String, Object?> schema,
  }) async {
    final feature = aiFeature(system);
    try {
      final answer = await inner.json(system: system, user: user, schema: schema);
      await _log(
        AiLogEntry(
          at: DateTime.now(),
          feature: feature,
          provider: label,
          outcome: AiOutcome.answered,
          count: suggestionCount(answer),
        ),
      );
      return answer;
    } catch (e) {
      await _log(
        AiLogEntry(
          at: DateTime.now(),
          feature: feature,
          provider: label,
          outcome: AiOutcome.failed,
          note: _short('$e'),
        ),
      );
      rethrow;
    }
  }
}

String _short(String s) => s.length > 200 ? '${s.substring(0, 200)}...' : s;

/// Records that the user applied [count] suggestions from [ai].
Future<void> logApplied(SyncedDatabase db, AiProvider ai, String feature, int count) async {
  try {
    await addAiLog(
      db,
      AiLogEntry(
        at: DateTime.now(),
        feature: feature,
        provider: ai.label,
        outcome: AiOutcome.applied,
        count: count,
      ),
    );
  } on Object {
    // As above.
  }
}
