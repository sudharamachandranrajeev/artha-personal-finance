import 'package:brahma_core/brahma_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/providers.dart';
import '../ai/draft_entry.dart';
import '../domain/ledger.dart' show uncategorizedId;
import 'books_check_page.dart' show aiProviderProvider, approveSend;
import 'entry_editor.dart';

/// Asks for a sentence, turns it into a draft and opens the entry form with
/// it. Nothing is saved here.
Future<void> addFromWords(BuildContext context, WidgetRef ref) async {
  final ai = await ref.read(aiProviderProvider.future);
  if (!context.mounted) return;
  if (ai == null) {
    showMessage(context, 'Turn on AI help in Settings first.');
    return;
  }
  final words = await showDialog<String>(context: context, builder: (_) => const _WordsDialog());
  if (words == null || words.isEmpty || !context.mounted) return;
  final accounts = [
    for (final a in await ref.read(accountsProvider.future))
      if (!a.closed && a.id != uncategorizedId && a.kind != 'equity')
        DraftAccount(a.id, a.name, a.kind, a.commodityId),
  ];
  final brief = draftBrief(words, accounts, ref.read(todayProvider));
  if (!context.mounted) return;
  if (ai.needsApproval && !await approveSend(context, ai, brief)) return;
  if (!context.mounted) return;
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
  EntryDraft? draft;
  Object? error;
  try {
    draft = await draftFromWords(ai, accounts, brief);
  } catch (e) {
    error = e;
  }
  navigator.pop();
  if (!context.mounted) return;
  if (error != null) {
    showError(context, error);
    return;
  }
  await openEntryEditor(context, draft: draft);
}

class _WordsDialog extends StatefulWidget {
  const _WordsDialog();
  @override
  State<_WordsDialog> createState() => _WordsDialogState();
}

class _WordsDialogState extends State<_WordsDialog> {
  final _text = TextEditingController();

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Add from words'),
    content: SizedBox(
      width: 480,
      child: TextField(
        controller: _text,
        autofocus: true,
        maxLines: 2,
        decoration: const InputDecoration(
          labelText: 'What happened?',
          helperText: 'For example: paid £42.50 at Tesco from Monzo yesterday',
        ),
        onSubmitted: (v) => Navigator.pop(context, v.trim()),
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(
        onPressed: () => Navigator.pop(context, _text.text.trim()),
        child: const Text('Fill the form'),
      ),
    ],
  );
}
