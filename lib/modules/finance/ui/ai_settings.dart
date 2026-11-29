import 'package:brahma_core/brahma_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/providers.dart';
import '../ai/ai_provider.dart';
import '../ai/cli_provider.dart';
import '../ai/suggestion_log.dart';
import '../insights/assistant.dart' show AssistantException;
import 'assistant_page.dart' show assistantKeyProvider;

const defaultOllamaModel = 'llama3.1';
const defaultClaudeModel = 'claude-opus-5-5';

/// The service behind each API-key choice (Claude has its own client).
OpenAiService? serviceOf(AiMode m) => switch (m) {
  AiMode.openai => OpenAiService.openai,
  AiMode.gemini => OpenAiService.gemini,
  AiMode.openrouter => OpenAiService.openrouter,
  AiMode.custom => OpenAiService.custom,
  _ => null,
};

CliTool? toolOf(AiMode m) => switch (m) {
  AiMode.claudeCode => CliTool.claudeCode,
  AiMode.codex => CliTool.codex,
  AiMode.antigravity => CliTool.antigravity,
  _ => null,
};

const apiModes = [AiMode.claude, AiMode.openai, AiMode.gemini, AiMode.openrouter, AiMode.custom];
const cliModes = [AiMode.claudeCode, AiMode.codex, AiMode.antigravity];

String aiTitle(AiMode m) => switch (m) {
  AiMode.off => 'No AI help',
  AiMode.local => 'Local model (Ollama)',
  AiMode.claude => 'Claude',
  AiMode.claudeCode => 'Claude Pro or Max (Claude Code)',
  AiMode.codex => 'ChatGPT Plus or Pro (Codex)',
  AiMode.antigravity => 'Google AI Pro or Ultra (Antigravity)',
  _ => serviceOf(m)!.title,
};

class AiSettings {
  const AiSettings({
    required this.mode,
    required this.url,
    required this.models,
    required this.customUrl,
    required this.keys,
  });
  final AiMode mode;

  /// The Ollama address.
  final String url;

  /// The model per choice; Ollama's under [AiMode.local].
  final Map<AiMode, String> models;
  final String customUrl;

  /// Choices with an API key saved on this device.
  final Set<AiMode> keys;

  String model(AiMode m) => models[m] ?? '';

  /// What [m] still needs before it can be used, or null when ready.
  String? missing(AiMode m) {
    if (apiModes.contains(m)) {
      if (m == AiMode.custom && customUrl.isEmpty) return 'Needs an address and a model';
      if (m != AiMode.custom && !keys.contains(m)) return 'Needs an API key';
      if (model(m).isEmpty) return 'Needs a model';
    }
    if (cliModes.contains(m) && !cliToolsSupported) return 'Windows and Linux only';
    return null;
  }
}

/// This device's AI choice. Kept in local settings and the keychain: an
/// address, tool or key on one computer means nothing on another.
final aiSettingsProvider = FutureProvider<AiSettings>((ref) async {
  ref.watch(revisionProvider);
  final session = ref.watch(sessionProvider);
  final db = session.db;
  return AiSettings(
    mode: parseAiMode(await db.localSetting(aiModeSetting)),
    url: await db.localSetting(aiOllamaUrlSetting) ?? defaultOllamaUrl,
    models: {
      AiMode.local: await db.localSetting(aiOllamaModelSetting) ?? defaultOllamaModel,
      AiMode.claude: await db.localSetting(aiModelSetting(AiMode.claude)) ?? defaultClaudeModel,
      for (final m in [...apiModes.skip(1), ...cliModes]) m: await db.localSetting(aiModelSetting(m)) ?? '',
    },
    customUrl: await db.localSetting(aiCustomUrlSetting) ?? '',
    keys: {
      for (final m in apiModes)
        if ((await session.keys.store.read(aiKeyName(m)))?.isNotEmpty ?? false) m,
    },
  );
});

/// The chosen provider, or null when AI is off or the choice is not set up.
final aiProviderProvider = FutureProvider<AiProvider?>((ref) async {
  final ai = await ref.watch(_chosenAiProvider.future);
  return ai == null ? null : LoggedAiProvider(ai, ref.watch(sessionProvider).db);
});

final _chosenAiProvider = FutureProvider<AiProvider?>((ref) async {
  final s = await ref.watch(aiSettingsProvider.future);
  ref.watch(assistantKeyProvider);
  final m = s.mode;
  if (m == AiMode.off || s.missing(m) != null) return null;
  final store = ref.watch(sessionProvider).keys.store;
  if (m == AiMode.local) return OllamaProvider(s.url, s.model(m));
  if (m == AiMode.claude) return ClaudeProvider((await store.read(aiKeyName(m)))!, model: s.model(m));
  if (toolOf(m) case final tool?) return CliProvider(tool, model: s.model(m));
  final service = serviceOf(m)!;
  return OpenAiCompatibleProvider(
    title: service.title,
    baseUrl: m == AiMode.custom ? s.customUrl : service.baseUrl,
    model: s.model(m),
    apiKey: await store.read(aiKeyName(m)),
  );
});

/// Runs [ask] behind an "Asking ..." dialog that cannot be dismissed, and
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

/// Shows exactly what will be sent to a provider that needs approval.
/// Nothing goes until the user says so.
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
              Text('This is the full detail needed: payees, memos and amounts. ${ai.sendNote}'),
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

class AiSettingsCard extends ConsumerWidget {
  const AiSettingsCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    Widget heading(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Text(text, style: Theme.of(context).textTheme.labelLarge),
      ),
    );
    return SectionCard(
      title: 'AI help',
      hint: 'settings.ai',
      padding: const EdgeInsets.only(bottom: 8),
      child: AsyncView(
        ref.watch(aiSettingsProvider),
        builder: (s) {
          Widget choice(AiMode m, String detail) {
            final missing = s.missing(m);
            return RadioListTile(
              value: m,
              title: Text(aiTitle(m)),
              subtitle: Text(missing == null ? detail : '$missing. $detail'),
              secondary: m == AiMode.off
                  ? null
                  : IconButton(
                      tooltip: 'Set up ${aiTitle(m)}',
                      icon: const Icon(Icons.edit_outlined),
                      onPressed: () => _edit(context, ref, s, m),
                    ),
            );
          }

          String api(AiMode m) => s.model(m).isEmpty ? 'Pay per use with your own key.' : s.model(m);
          return Column(
            children: [
              RadioGroup<AiMode>(
                groupValue: s.mode,
                onChanged: (m) => _choose(context, ref, s, m!),
                child: Column(
                  children: [
                    choice(AiMode.off, 'Book checks and the month-end list still work without it.'),
                    choice(
                      AiMode.local,
                      '${s.model(AiMode.local)} at ${s.url}. Free; nothing leaves your own computers.',
                    ),
                    heading('Your own API key · pay per use · you approve each send'),
                    for (final m in apiModes)
                      choice(
                        m,
                        m == AiMode.custom
                            ? (s.customUrl.isEmpty
                                  ? 'Any service that speaks the OpenAI format: DeepSeek, Groq, Mistral, LM Studio...'
                                  : '${s.model(m)} at ${s.customUrl}')
                            : api(m),
                      ),
                    heading('Your subscription · this computer only · you approve each send'),
                    for (final m in cliModes)
                      choice(
                        m,
                        'Uses ${toolOf(m)!.title}, signed in to ${toolOf(m)!.plan}. Counts toward its limits.',
                      ),
                  ],
                ),
              ),
              const ListTile(
                dense: true,
                subtitle: Text(
                  'AI only suggests. It never changes your books; you apply any fix yourself, and it can be '
                  'undone. If one choice stops working, pick another.',
                ),
              ),
              ListTile(
                leading: const Icon(Icons.history),
                title: const Text('AI activity'),
                subtitle: const Text(
                  'When AI was asked, by which provider, and what you applied. Counts only.',
                ),
                onTap: () => showDialog<void>(context: context, builder: (_) => const _AiLogDialog()),
              ),
            ],
          );
        },
      ),
    );
  }

  /// Picks [m], setting it up first when it is not ready.
  Future<void> _choose(BuildContext context, WidgetRef ref, AiSettings s, AiMode m) async {
    if (s.missing(m) != null && !await _edit(context, ref, s, m)) return;
    await ref.read(sessionProvider).db.setLocalSetting(aiModeSetting, m.name);
    ref.invalidate(aiSettingsProvider);
  }

  /// Opens [m]'s set-up dialog and saves it. True when saved.
  Future<bool> _edit(BuildContext context, WidgetRef ref, AiSettings s, AiMode m) async {
    final picked = await showDialog<_Setup>(context: context, builder: (_) => _SetupDialog(m, s));
    if (picked == null || !context.mounted) return false;
    return guarded(context, () async {
      final session = ref.read(sessionProvider);
      final db = session.db;
      if (m == AiMode.local) {
        checkOllamaUrl(picked.url);
        if (picked.model.isEmpty) throw AssistantException('Enter a model name, like $defaultOllamaModel');
        await db.setLocalSetting(aiOllamaUrlSetting, picked.url);
        await db.setLocalSetting(aiOllamaModelSetting, picked.model);
      } else {
        if (m == AiMode.custom) {
          checkAiUrl(picked.url, example: 'https://api.example.com/v1');
          await db.setLocalSetting(aiCustomUrlSetting, picked.url);
        }
        if (apiModes.contains(m)) {
          if (picked.key.isNotEmpty) {
            if (picked.key.contains(RegExp(r'\s')) || picked.key.length < 8) {
              throw AssistantException('That does not look like an API key.');
            }
            await session.keys.store.write(aiKeyName(m), picked.key);
          } else if (m != AiMode.custom && !s.keys.contains(m)) {
            throw AssistantException('Enter the API key.');
          }
          if (picked.model.isEmpty) throw AssistantException('Choose a model.');
        }
        await db.setLocalSetting(aiModelSetting(m), picked.model);
      }
      ref
        ..invalidate(aiSettingsProvider)
        ..invalidate(assistantKeyProvider);
    });
  }
}

typedef _Setup = ({String url, String key, String model});

class _SetupDialog extends StatefulWidget {
  const _SetupDialog(this.mode, this.settings);
  final AiMode mode;
  final AiSettings settings;
  @override
  State<_SetupDialog> createState() => _SetupDialogState();
}

class _SetupDialogState extends State<_SetupDialog> {
  AiMode get m => widget.mode;
  late final _url = TextEditingController(
    text: m == AiMode.local ? widget.settings.url : widget.settings.customUrl,
  );
  final _key = TextEditingController();
  late final _model = TextEditingController(text: widget.settings.model(m));
  List<String> _models = const [];
  String? _loadError;
  bool _loading = false;
  String? _found;

  @override
  void initState() {
    super.initState();
    if (toolOf(m) case final tool? when cliToolsSupported) _found = locateCli(tool);
  }

  @override
  void dispose() {
    _url.dispose();
    _key.dispose();
    _model.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final saved = ProviderScope.containerOf(context, listen: false).read(sessionProvider).keys.store;
      final key = _key.text.trim().isNotEmpty ? _key.text.trim() : await saved.read(aiKeyName(m)) ?? '';
      final list = m == AiMode.claude
          ? await ClaudeProvider(key).models()
          : await OpenAiCompatibleProvider(
              title: serviceOf(m)!.title,
              baseUrl: m == AiMode.custom ? _url.text.trim() : serviceOf(m)!.baseUrl,
              model: '',
              apiKey: key,
            ).models();
      setState(() => _models = list);
    } catch (e) {
      setState(() => _loadError = describeError(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tool = toolOf(m);
    final api = apiModes.contains(m);
    final hasKey = widget.settings.keys.contains(m);
    return AlertDialog(
      title: Text(aiTitle(m)),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (tool != null) ...[
                Text(
                  !cliToolsSupported
                      ? '${tool.title} runs on Windows, Linux and macOS only.'
                      : _found != null
                      ? 'Found ${tool.title} at $_found. Make sure you have run "${tool.command}" once and '
                            'signed in to ${tool.plan}.'
                      : '${tool.title} is not installed. Install it from ${tool.installFrom}, open a terminal, '
                            'run "${tool.command}" once and sign in to ${tool.plan}.',
                ),
                const SizedBox(height: 8),
                Text(
                  'Artha runs it with its tools switched off, in an empty folder, and shows you what will be '
                  'sent first.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 12),
              ],
              if (m == AiMode.local || m == AiMode.custom) ...[
                TextField(
                  controller: _url,
                  decoration: InputDecoration(
                    labelText: 'Address',
                    helperText: m == AiMode.local ? defaultOllamaUrl : 'Like https://api.deepseek.com/v1',
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if (api) ...[
                TextField(
                  controller: _key,
                  obscureText: true,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: m == AiMode.custom ? 'API key (if the service needs one)' : 'API key',
                    helperText: hasKey
                        ? 'A key is saved. Leave blank to keep it.'
                        : 'Get one at ${m == AiMode.claude ? 'console.anthropic.com' : serviceOf(m)!.keyFrom}. '
                              'Kept in this device\'s keychain only.',
                    helperMaxLines: 2,
                  ),
                ),
                const SizedBox(height: 12),
              ],
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: DropdownMenu<String>(
                      controller: _model,
                      expandedInsets: EdgeInsets.zero,
                      enableFilter: true,
                      requestFocusOnTap: true,
                      menuHeight: 320,
                      label: Text(tool != null ? 'Model (optional)' : 'Model'),
                      helperText: switch (m) {
                        AiMode.local => 'As shown by: ollama list',
                        _ when tool != null => "Leave blank for ${tool.title}'s default",
                        _ => _models.isEmpty ? 'Type one, or load the list' : '${_models.length} available',
                      },
                      dropdownMenuEntries: [
                        for (final id in _models) DropdownMenuEntry(value: id, label: id),
                      ],
                    ),
                  ),
                  if (api) ...[
                    const SizedBox(width: 8),
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: _loading
                          ? const SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : TextButton(onPressed: _load, child: const Text('Load models')),
                    ),
                  ],
                ],
              ),
              if (_loadError case final e?) ...[
                const SizedBox(height: 8),
                Text(e, style: TextStyle(color: Theme.of(context).colorScheme.error)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          onPressed: () => Navigator.pop(context, (
            url: _url.text.trim(),
            key: _key.text.trim(),
            model: _model.text.trim(),
          )),
          child: const Text('Save'),
        ),
      ],
    );
  }
}

final _aiLogProvider = FutureProvider<List<AiLogEntry>>((ref) async {
  ref.watch(revisionProvider);
  return readAiLog(ref.watch(sessionProvider).db);
});

class _AiLogDialog extends ConsumerWidget {
  const _AiLogDialog();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    String when(DateTime t) =>
        '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} '
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    String what(AiLogEntry e) => switch (e.outcome) {
      AiOutcome.answered => '${e.count} ${e.count == 1 ? 'suggestion' : 'suggestions'}',
      AiOutcome.applied => 'You applied ${e.count}',
      AiOutcome.failed => 'No answer: ${e.note}',
    };
    final log = ref.watch(_aiLogProvider);
    return AlertDialog(
      title: const Text('AI activity'),
      content: SizedBox(
        width: 520,
        height: 420,
        child: AsyncView(
          log,
          builder: (entries) => entries.isEmpty
              ? const Center(child: Text('AI has not been asked anything on this device yet.'))
              : ListView(
                  children: [
                    for (final e in entries)
                      ListTile(
                        dense: true,
                        leading: Icon(switch (e.outcome) {
                          AiOutcome.answered => Icons.auto_awesome,
                          AiOutcome.applied => Icons.check_circle_outline,
                          AiOutcome.failed => Icons.error_outline,
                        }),
                        title: Text('${e.feature} · ${what(e)}'),
                        subtitle: Text('${when(e.at)} · ${e.provider}'),
                      ),
                  ],
                ),
        ),
      ),
      actions: [
        if (log.value?.isNotEmpty ?? false)
          TextButton(
            onPressed: () async {
              await clearAiLog(ref.read(sessionProvider).db);
              ref.invalidate(_aiLogProvider);
            },
            child: const Text('Clear'),
          ),
        FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
      ],
    );
  }
}
