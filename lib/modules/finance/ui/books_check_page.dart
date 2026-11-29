import 'package:brahma_core/brahma_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/providers.dart';
import '../ai/ai_provider.dart';
import '../ai/books_check.dart';
import 'ai_settings.dart';
import 'entry_editor.dart';

final booksFindingsProvider = FutureProvider<List<BooksFinding>>((ref) async {
  final r = await ref.watch(reportsProvider.future);
  return booksFindings(r, ref.watch(todayProvider));
});

final monthEndProvider = FutureProvider<List<MonthEndItem>>((ref) async {
  final r = await ref.watch(reportsProvider.future);
  return monthEndChecklist(r, await ref.watch(booksFindingsProvider.future), ref.watch(todayProvider));
});

Future<void> openBooksCheck(BuildContext context) =>
    Navigator.push(context, MaterialPageRoute(builder: (_) => const BooksCheckPage()));

Status _status(Severity s) => switch (s) {
  Severity.problem => Status.serious,
  Severity.warning => Status.warning,
  Severity.info => Status.info,
};

/// Exact checks of the books, with optional AI advice on what went wrong.
class BooksCheckPage extends ConsumerStatefulWidget {
  const BooksCheckPage({super.key});
  @override
  ConsumerState<BooksCheckPage> createState() => _BooksCheckPageState();
}

class _BooksCheckPageState extends ConsumerState<BooksCheckPage> {
  BooksReview? _review;
  bool _busy = false;

  Future<void> _explain(AiProvider ai, List<BooksFinding> findings) async {
    final r = await ref.read(reportsProvider.future);
    final brief = await booksBrief(r, findings, ref.read(todayProvider));
    if (!mounted) return;
    if (ai.needsApproval && !await approveSend(context, ai, brief.text)) return;
    setState(() => _busy = true);
    try {
      final review = await reviewBooks(ai, findings, brief);
      if (mounted) setState(() => _review = review);
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final findings = ref.watch(booksFindingsProvider);
    final ai = ref.watch(aiProviderProvider).value;
    return PageScaffold(
      title: 'Check my books',
      actions: [
        IconButton(
          tooltip: 'Check again',
          icon: const Icon(Icons.refresh),
          onPressed: () {
            setState(() => _review = null);
            ref
              ..invalidate(booksFindingsProvider)
              ..invalidate(monthEndProvider);
          },
        ),
      ],
      body: AsyncView(
        findings,
        onRetry: () => ref.invalidate(booksFindingsProvider),
        builder: (list) => ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (list.isEmpty)
              const EmptyState(
                icon: Icons.verified_outlined,
                title: 'Your books add up',
                message:
                    'Every entry balances, the trial balance agrees and each account matches its latest '
                    'statement balance.',
              )
            else ...[
              for (var i = 0; i < list.length; i++) _finding(i, list[i]),
              const SizedBox(height: 16),
              _aiBar(ai, list),
              if (_review case final review?) ...[
                const SizedBox(height: 16),
                if (review.summary.isNotEmpty) Text(review.summary),
                Text(
                  'Advice from ${review.by}. Check it before changing anything.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ],
            const SizedBox(height: 16),
            AsyncView(
              ref.watch(monthEndProvider),
              builder: (items) => SectionCard(
                title: 'Month end',
                hint: 'books.monthEnd',
                padding: const EdgeInsets.only(bottom: 8),
                child: Column(
                  children: [
                    for (final m in items)
                      ListTile(
                        dense: true,
                        leading: Icon(
                          m.done ? Status.good.icon : Icons.radio_button_unchecked,
                          color: m.done ? Status.good.color : null,
                        ),
                        title: Text(m.title),
                        subtitle: m.detail.isEmpty ? null : Text(m.detail),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _finding(int i, BooksFinding f) {
    final advice = _review?.items.where((a) => a.finding == i).toList() ?? const [];
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              leading: Icon(_status(f.severity).icon, color: _status(f.severity).color),
              title: Text(f.title),
            ),
            for (final h in f.hints)
              Padding(
                padding: const EdgeInsets.fromLTRB(72, 0, 16, 8),
                child: Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  children: [
                    Text(h.text),
                    for (final (n, id) in h.entryIds.indexed)
                      ActionChip(
                        avatar: const Icon(Icons.receipt_long, size: 16),
                        label: Text(h.entryIds.length == 1 ? 'Open' : 'Open ${n + 1}'),
                        onPressed: () => openEntryById(context, ref, id),
                      ),
                  ],
                ),
              ),
            for (final a in advice)
              Padding(
                padding: const EdgeInsets.fromLTRB(72, 0, 16, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(a.cause),
                    const SizedBox(height: 4),
                    Text('Next: ${a.nextStep}', style: const TextStyle(fontWeight: FontWeight.w600)),
                    if (a.entryIds.isNotEmpty)
                      Wrap(
                        spacing: 8,
                        children: [
                          for (final (n, id) in a.entryIds.indexed)
                            ActionChip(
                              avatar: const Icon(Icons.receipt_long, size: 16),
                              label: Text('Open entry ${n + 1}'),
                              onPressed: () => openEntryById(context, ref, id),
                            ),
                        ],
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _aiBar(AiProvider? ai, List<BooksFinding> list) {
    if (ai == null) {
      return ListTile(
        leading: const Icon(Icons.auto_awesome_outlined),
        title: const Text('AI help is off'),
        subtitle: const Text('Turn it on in Settings > AI help to get an explanation of each problem.'),
      );
    }
    return Align(
      alignment: Alignment.centerLeft,
      child: FilledButton.icon(
        onPressed: _busy ? null : () => _explain(ai, list),
        icon: _busy
            ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.auto_awesome),
        label: Text(_busy ? 'Asking ${ai.label}...' : 'Explain with ${ai.label}'),
      ),
    );
  }
}

/// Settings card: AI off, a local model, or Claude.
