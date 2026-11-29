import 'package:brahma_core/brahma_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/providers.dart';
import '../ai/ai_provider.dart';
import '../ai/books_check.dart';
import '../insights/assistant.dart' show AssistantException;
import 'assistant_page.dart' show askForKey, assistantKeyProvider;
import 'entry_editor.dart';

const defaultOllamaModel = 'llama3.1';

typedef AiSettings = ({AiMode mode, String url, String model});

/// This device's AI choice. Kept in local settings: an Ollama address on one
/// computer means nothing on another.
final aiSettingsProvider = FutureProvider<AiSettings>((ref) async {
  ref.watch(revisionProvider);
  final db = ref.watch(sessionProvider).db;
  return (
    mode: parseAiMode(await db.localSetting(aiModeSetting)),
    url: await db.localSetting(aiOllamaUrlSetting) ?? defaultOllamaUrl,
    model: await db.localSetting(aiOllamaModelSetting) ?? defaultOllamaModel,
  );
});

/// The chosen provider, or null when AI is off or Claude has no key.
final aiProviderProvider = FutureProvider<AiProvider?>((ref) async {
  final s = await ref.watch(aiSettingsProvider.future);
  switch (s.mode) {
    case AiMode.off:
      return null;
    case AiMode.local:
      return OllamaProvider(s.url, s.model);
    case AiMode.claude:
      final key = await ref.watch(assistantKeyProvider.future);
      return key == null ? null : ClaudeProvider(key);
  }
});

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

/// Shows exactly what will be sent to a provider that needs approval.
/// Nothing goes until the user says so.
/// Runs [ask] behind a "Asking ..." dialog that cannot be dismissed, and
/// returns its result (errors are rethrown after the dialog closes).
Future<T> askWithProgress<T>(BuildContext context, AiProvider ai, Future<T> Function() ask) async {
  final navigator = Navigator.of(context);
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => AlertDialog(
      content: Row(
        children: [
          const CircularProgressIndicator(),
          const SizedBox(width: 16),
          Expanded(child: Text('Asking ${ai.label}...')),
        ],
      ),
    ),
  );
  try {
    return await ask();
  } finally {
    navigator.pop();
  }
}

Future<bool> approveSend(BuildContext context, AiProvider ai, String text) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Send this to ${ai.label}?'),
        content: SizedBox(
          width: 640,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'This is the full detail needed: payees, memos and amounts. '
                'It is sent once, over HTTPS, and billed to your Anthropic account.',
              ),
              const SizedBox(height: 12),
              Flexible(
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    border: Border.all(color: Theme.of(context).dividerColor),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      text,
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Send')),
        ],
      ),
    ) ==
    true;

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
class AiSettingsCard extends ConsumerWidget {
  const AiSettingsCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return SectionCard(
      title: 'AI help',
      hint: 'settings.ai',
      padding: const EdgeInsets.only(bottom: 8),
      child: AsyncView(
        ref.watch(aiSettingsProvider),
        builder: (s) => Column(
          children: [
            RadioGroup<AiMode>(
              groupValue: s.mode,
              onChanged: (m) => _setMode(context, ref, m!),
              child: Column(
                children: [
                  const RadioListTile(value: AiMode.off, title: Text('No AI help')),
                  RadioListTile(
                    value: AiMode.local,
                    title: const Text('Local model (Ollama)'),
                    subtitle: Text(
                      '${s.model} at ${s.url}. Sees full detail; nothing leaves your own computers.',
                    ),
                    secondary: IconButton(
                      tooltip: 'Change model',
                      icon: const Icon(Icons.edit_outlined),
                      onPressed: () => _editLocal(context, ref, s),
                    ),
                  ),
                  const RadioListTile(
                    value: AiMode.claude,
                    title: Text('Claude'),
                    subtitle: Text(
                      'Uses your Anthropic key. Sees full detail, but only after you read and approve '
                      'exactly what is sent, every time.',
                    ),
                  ),
                ],
              ),
            ),
            const ListTile(
              dense: true,
              subtitle: Text(
                'AI only suggests. It never changes your books; you apply any fix yourself, and it can be undone.',
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _setMode(BuildContext context, WidgetRef ref, AiMode m) async {
    if (m == AiMode.claude && await ref.read(assistantKeyProvider.future) == null) {
      if (!context.mounted || !await askForKey(context, ref)) return;
    }
    await ref.read(sessionProvider).db.setLocalSetting(aiModeSetting, m.name);
    ref.invalidate(aiSettingsProvider);
  }

  Future<void> _editLocal(BuildContext context, WidgetRef ref, AiSettings s) async {
    final picked = await showDialog<({String url, String model})>(
      context: context,
      builder: (_) => _LocalModelDialog(s.url, s.model),
    );
    if (picked == null || !context.mounted) return;
    final (url: u, model: m) = picked;
    await guarded(context, () async {
      checkOllamaUrl(u);
      if (m.isEmpty) throw AssistantException('Enter a model name, like $defaultOllamaModel');
      final db = ref.read(sessionProvider).db;
      await db.setLocalSetting(aiOllamaUrlSetting, u);
      await db.setLocalSetting(aiOllamaModelSetting, m);
      ref.invalidate(aiSettingsProvider);
    });
  }
}

class _LocalModelDialog extends StatefulWidget {
  const _LocalModelDialog(this.url, this.model);
  final String url;
  final String model;
  @override
  State<_LocalModelDialog> createState() => _LocalModelDialogState();
}

class _LocalModelDialogState extends State<_LocalModelDialog> {
  late final _url = TextEditingController(text: widget.url);
  late final _model = TextEditingController(text: widget.model);

  @override
  void dispose() {
    _url.dispose();
    _model.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Local model'),
    content: SizedBox(
      width: 420,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _url,
            decoration: const InputDecoration(labelText: 'Address', helperText: defaultOllamaUrl),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _model,
            decoration: const InputDecoration(labelText: 'Model', helperText: 'As shown by: ollama list'),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(
        onPressed: () => Navigator.pop(context, (url: _url.text.trim(), model: _model.text.trim())),
        child: const Text('Save'),
      ),
    ],
  );
}
