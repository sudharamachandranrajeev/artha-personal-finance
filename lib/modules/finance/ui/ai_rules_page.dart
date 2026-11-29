import 'package:brahma_core/brahma_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/providers.dart';
import '../ai/suggestion_log.dart' show logApplied;
import '../ai/ai_provider.dart';
import '../ai/categorise.dart' show CategoryOption;
import '../ai/rule_suggest.dart';
import '../domain/ledger.dart' show uncategorizedId;
import 'ai_settings.dart' show aiProviderProvider, approveSend;
import 'common.dart';

/// Opens AI rule suggestions, or says why not.
Future<void> openAiRules(BuildContext context, WidgetRef ref) async {
  final ai = await ref.read(aiProviderProvider.future);
  if (!context.mounted) return;
  if (ai == null) {
    showMessage(context, 'Turn on AI help in Settings first.');
    return;
  }
  final ledger = ref.read(sessionProvider).ledger;
  final rules = await ledger.categoryRules();
  final groups = await filedGroups(ledger);
  final open = uncovered(groups, rules);
  if (!context.mounted) return;
  // One pattern can join several texts ("TESCO 2041", "TESCO 3310"), so count entries, not texts.
  if (open.fold(0, (n, g) => n + g.count) < ruleMinEntries) {
    showMessage(context, 'Nothing to learn from yet: file a few more transactions first.');
    return;
  }
  final categories = [
    for (final a in await ref.read(accountsProvider.future))
      if (a.isCategory && !a.closed && a.id != uncategorizedId) CategoryOption(a.id, a.name, a.kind),
  ];
  final brief = ruleBrief(open, categories);
  if (!context.mounted) return;
  if (ai.needsApproval && !await approveSend(context, ai, brief)) return;
  if (!context.mounted) return;
  await Navigator.push(
    context,
    MaterialPageRoute(
      builder: (_) => AiRulesPage(
        ai: ai,
        advice: suggestRules(ai, brief, groups, categories, rules),
        categories: categories,
      ),
    ),
  );
}

/// Suggested rules to tick and add. Nothing changes until Add.
class AiRulesPage extends ConsumerStatefulWidget {
  const AiRulesPage({super.key, required this.ai, required this.advice, required this.categories});
  final AiProvider ai;
  final Future<List<RuleAdvice>> advice;
  final List<CategoryOption> categories;

  @override
  ConsumerState<AiRulesPage> createState() => _AiRulesPageState();
}

class _AiRulesPageState extends ConsumerState<AiRulesPage> {
  late final Future<List<RuleAdvice>> _advice = widget.advice.then((list) {
    if (mounted) setState(() => _chosen.addAll(list));
    return list;
  });
  final _chosen = <RuleAdvice>{};
  bool _adding = false;

  Future<void> _add() async {
    setState(() => _adding = true);
    final chosen = _chosen.toList();
    final messenger = ScaffoldMessenger.of(context);
    final scope = ProviderScope.containerOf(context, listen: false);
    try {
      final r = await ref.mutate((s) => applyRuleAdvice(s.ledger, chosen));
      await logApplied(ref.read(sessionProvider).db, widget.ai, 'Suggest rules', r.added);
      messenger.showSnackBar(
        SnackBar(
          content: Text('Added ${r.added} ${r.added == 1 ? 'rule' : 'rules'}'),
          action: SnackBarAction(
            label: 'Undo',
            onPressed: () async {
              await r.undo();
              scope.read(revisionProvider.notifier).bump();
              scope.read(syncProvider.notifier).soon();
            },
          ),
        ),
      );
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) {
        showError(context, e);
        setState(() => _adding = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final names = {for (final c in widget.categories) c.id: c.name};
    return PageScaffold(
      title: 'Suggested rules',
      body: FutureBuilder(
        future: _advice,
        builder: (context, snap) {
          if (snap.hasError) return ErrorPanel(describeError(snap.error!));
          final list = snap.data;
          if (list == null) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(),
                  const SizedBox(height: 16),
                  Text('Asking ${widget.ai.label}...'),
                ],
              ),
            );
          }
          if (list.isEmpty) {
            return EmptyState(
              icon: Icons.rule_outlined,
              title: 'No suggestions',
              message: 'Nothing ${widget.ai.label} suggested matched your past filing closely enough.',
            );
          }
          return Column(
            children: [
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    Text(
                      'From ${widget.ai.label}, each checked against your past filing. Untick any you '
                      'do not want; you can undo adding them.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    for (final a in list)
                      CheckboxListTile(
                        value: _chosen.contains(a),
                        onChanged: (v) => setState(() => v! ? _chosen.add(a) : _chosen.remove(a)),
                        title: Text('“${a.pattern}”  →  ${names[a.categoryId]}'),
                        subtitle: Text(
                          [
                            if (a.payee != null) 'Shows as ${a.payee}',
                            'Matches ${a.matched} past ${a.matched == 1 ? 'entry' : 'entries'}',
                            a.reason,
                          ].join('  ·  '),
                        ),
                      ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(16),
                child: Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton.icon(
                    onPressed: _chosen.isEmpty || _adding ? null : _add,
                    icon: const Icon(Icons.add),
                    label: Text('Add ${_chosen.length}'),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
