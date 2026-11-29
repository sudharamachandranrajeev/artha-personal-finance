import 'package:brahma_core/brahma_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/providers.dart';
import '../ai/suggestion_log.dart' show logApplied;
import '../ai/ai_provider.dart';
import '../ai/categorise.dart';
import '../domain/ledger.dart' show uncategorizedId;
import 'ai_settings.dart' show aiProviderProvider, approveSend;
import 'common.dart';

/// Opens the AI category suggestions for the review queue, or says why not.
Future<void> openAiCategorise(BuildContext context, WidgetRef ref) async {
  final ai = await ref.read(aiProviderProvider.future);
  if (!context.mounted) return;
  if (ai == null) {
    showMessage(context, 'Turn on AI help in Settings first.');
    return;
  }
  final items = await reviewItems(ref.read(sessionProvider).ledger);
  if (!context.mounted) return;
  if (items.isEmpty) {
    showMessage(context, 'Nothing simple to file: transfers and splits change in the editor.');
    return;
  }
  final categories = [
    for (final a in await ref.read(accountsProvider.future))
      if (a.isCategory && !a.closed && a.id != uncategorizedId) CategoryOption(a.id, a.name, a.kind),
  ];
  final brief = categoriseBrief(items, categories);
  if (!context.mounted) return;
  if (ai.needsApproval && !await approveSend(context, ai, brief)) return;
  if (!context.mounted) return;
  await Navigator.push(
    context,
    MaterialPageRoute(
      builder: (_) => AiCategorisePage(ai: ai, items: items, categories: categories, brief: brief),
    ),
  );
}

/// Suggestions to tick and apply. Nothing changes until Apply.
class AiCategorisePage extends ConsumerStatefulWidget {
  const AiCategorisePage({
    super.key,
    required this.ai,
    required this.items,
    required this.categories,
    required this.brief,
  });
  final AiProvider ai;
  final List<ReviewItem> items;
  final List<CategoryOption> categories;
  final String brief;

  @override
  ConsumerState<AiCategorisePage> createState() => _AiCategorisePageState();
}

class _AiCategorisePageState extends ConsumerState<AiCategorisePage> {
  late final Future<List<CategoryAdvice>> _advice =
      suggestCategories(widget.ai, widget.items, widget.categories, widget.brief).then((list) {
        if (mounted) setState(() => _chosen.addAll(list));
        return list;
      });
  final _chosen = <CategoryAdvice>{};
  bool _applying = false;

  Future<void> _apply() async {
    setState(() => _applying = true);
    final chosen = _chosen.toList();
    final messenger = ScaffoldMessenger.of(context);
    // Undo can come after this page has closed, so it uses the app's scope.
    final scope = ProviderScope.containerOf(context, listen: false);
    try {
      final r = await ref.mutate((s) => applyCategoryAdvice(s.ledger, chosen));
      await logApplied(ref.read(sessionProvider).db, widget.ai, 'Suggest categories', r.changed);
      messenger.showSnackBar(
        SnackBar(
          content: Text('Filed ${r.changed} ${r.changed == 1 ? 'entry' : 'entries'}'),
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
        setState(() => _applying = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final names = {for (final c in widget.categories) c.id: c.name};
    return PageScaffold(
      title: 'Suggested categories',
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
                  Text('Asking ${widget.ai.label} about ${widget.items.length} entries...'),
                ],
              ),
            );
          }
          if (list.isEmpty) {
            return EmptyState(
              icon: Icons.category_outlined,
              title: 'No suggestions',
              message: '${widget.ai.label} could not place any of these with confidence. File them by hand.',
            );
          }
          return Column(
            children: [
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    Text(
                      'From ${widget.ai.label}. Untick any you disagree with. Applying marks them reviewed; '
                      'you can undo it.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    for (final a in list)
                      CheckboxListTile(
                        value: _chosen.contains(a),
                        onChanged: (v) => setState(() => v! ? _chosen.add(a) : _chosen.remove(a)),
                        title: Text(
                          '${a.item.payee.isEmpty ? a.item.memo : a.item.payee}  '
                          '${money(a.item.amount, a.item.currency, signed: true)}',
                        ),
                        subtitle: Text('${niceDate(a.item.date)}  →  ${names[a.categoryId]}  ·  ${a.reason}'),
                      ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(16),
                child: Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton.icon(
                    onPressed: _chosen.isEmpty || _applying ? null : _apply,
                    icon: const Icon(Icons.done),
                    label: Text('Apply ${_chosen.length}'),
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
