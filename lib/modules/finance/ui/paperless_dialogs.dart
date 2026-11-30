/// Connecting to the user's Paperless-ngx server and picking a statement
/// from it. The address and tag are device settings; the token lives in the
/// keychain only.
library;

import 'package:brahma_core/brahma_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/providers.dart';
import '../import/paperless.dart';

const _urlKey = 'paperless.url';
const _tagKey = 'paperless.tag';
const _tokenKey = 'paperless.token';

/// The saved connection, or the set-up dialog when there is none (or when
/// [setUp] asks for it). Null when the user cancels.
Future<({PaperlessClient client, int tag})?> paperlessConnection(
  BuildContext context,
  WidgetRef ref, {
  bool setUp = false,
}) async {
  final s = ref.read(sessionProvider);
  final url = await s.db.localSetting(_urlKey);
  final tag = int.tryParse(await s.db.localSetting(_tagKey) ?? '');
  final token = await s.keys.store.read(_tokenKey);
  if (!setUp && url != null && tag != null && token != null && token.isNotEmpty) {
    return (client: PaperlessClient(url, token), tag: tag);
  }
  if (!context.mounted) return null;
  final saved = await showDialog<({String url, String token, int tag})>(
    context: context,
    builder: (_) => _SetUpDialog(url: url, hasToken: token != null && token.isNotEmpty),
  );
  if (saved == null) return null;
  final newToken = saved.token.isNotEmpty ? saved.token : token!;
  await s.db.setLocalSetting(_urlKey, saved.url);
  await s.db.setLocalSetting(_tagKey, '${saved.tag}');
  await s.keys.store.write(_tokenKey, newToken);
  return (client: PaperlessClient(saved.url, newToken), tag: saved.tag);
}

class _SetUpDialog extends ConsumerStatefulWidget {
  const _SetUpDialog({this.url, required this.hasToken});
  final String? url;
  final bool hasToken;

  @override
  ConsumerState<_SetUpDialog> createState() => _SetUpDialogState();
}

class _SetUpDialogState extends ConsumerState<_SetUpDialog> {
  late final _url = TextEditingController(text: widget.url ?? 'https://');
  final _token = TextEditingController();
  List<PaperlessTag>? _tags;
  int? _tag;
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _url.dispose();
    _token.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    PaperlessClient? c;
    try {
      final token = _token.text.trim().isNotEmpty
          ? _token.text.trim()
          : await ref.read(sessionProvider).keys.store.read(_tokenKey) ?? '';
      if (token.isEmpty) throw PaperlessException('Paste the API token from Paperless (My Profile).');
      c = PaperlessClient(_url.text, token);
      final tags = await c.tags();
      if (tags.isEmpty) {
        throw PaperlessException('Paperless has no tags yet. Tag your statements, then connect.');
      }
      setState(() {
        _tags = tags;
        _tag = tags
            .firstWhere((t) => t.name.toLowerCase().contains('statement'), orElse: () => tags.first)
            .id;
      });
    } on PaperlessException catch (e) {
      setState(() => _error = e.message);
    } finally {
      c?.close();
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tags = _tags;
    return AlertDialog(
      title: const Text('Connect Paperless'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Artha reads statements from your own Paperless-ngx server. The token stays in this '
              "device's keychain and is sent only to this address.",
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _url,
              decoration: const InputDecoration(labelText: 'Server address'),
              keyboardType: TextInputType.url,
              autocorrect: false,
              onChanged: (_) => setState(() => _tags = null),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _token,
              decoration: InputDecoration(
                labelText: 'API token',
                helperText: widget.hasToken
                    ? 'Leave empty to keep the saved token'
                    : 'Paperless → My Profile',
              ),
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              onChanged: (_) => setState(() => _tags = null),
            ),
            if (tags != null) ...[
              const SizedBox(height: 12),
              DropdownButtonFormField<int>(
                initialValue: _tag,
                decoration: const InputDecoration(labelText: 'Tag on your statements'),
                items: [for (final t in tags) DropdownMenuItem(value: t.id, child: Text(t.name))],
                onChanged: (v) => setState(() => _tag = v),
              ),
            ],
            if (_error != null) ...[const SizedBox(height: 12), StatusLabel(Status.warning, _error!)],
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        if (tags == null)
          FilledButton(onPressed: _busy ? null : _connect, child: Text(_busy ? 'Connecting…' : 'Connect'))
        else
          FilledButton(
            onPressed: _tag == null
                ? null
                : () => Navigator.pop(context, (
                    url: paperlessBase(_url.text).toString(),
                    token: _token.text.trim(),
                    tag: _tag!,
                  )),
            child: const Text('Save'),
          ),
      ],
    );
  }
}

/// The documents under the chosen tag, newest first. Returns the picked one,
/// or null; [onSettings] runs when the user asks to change the connection.
Future<PaperlessDocument?> pickPaperlessDocument(
  BuildContext context,
  List<PaperlessDocument> docs, {
  required VoidCallback onSettings,
}) => showDialog<PaperlessDocument>(
  context: context,
  builder: (context) => SimpleDialog(
    title: const Text('Statements in Paperless'),
    children: [
      if (docs.isEmpty)
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 24, vertical: 8),
          child: Text('No documents have that tag yet.'),
        ),
      for (final d in docs)
        ListTile(
          leading: const Icon(Icons.description_outlined),
          title: Text(d.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text('${d.created.isEmpty ? '' : '${niceDate(d.created)} · '}${d.fileName}'),
          onTap: () => Navigator.pop(context, d),
        ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            icon: const Icon(Icons.settings_outlined),
            label: const Text('Change connection'),
            onPressed: () {
              Navigator.pop(context);
              onSettings();
            },
          ),
        ),
      ),
    ],
  ),
);
