/// Optional AI help for the books. The user picks one provider per device in
/// Settings, so one can stand in when the other breaks:
///
/// * local: an Ollama model on this computer or the user's own network. It
///   sees full detail and nothing leaves the user's machines.
/// * claude: Claude over HTTPS with the user's own key. It also sees full
///   detail, but only after the user has read and approved what is sent.
///
/// AI never writes to the ledger. It returns suggestions; the user applies
/// them through the normal, validated ledger methods.
library;

import 'dart:async';
import 'dart:convert';

import 'package:brahma_core/brahma_core.dart';
import 'package:http/http.dart' as http;

import '../insights/assistant.dart' show AssistantException, assistantKeyName;

enum AiMode { off, local, claude }

/// Device settings (local, not synced: the Ollama address is per machine).
const aiModeSetting = 'ai.mode';
const aiOllamaUrlSetting = 'ai.ollama.url';
const aiOllamaModelSetting = 'ai.ollama.model';
const defaultOllamaUrl = 'http://localhost:11434';

/// The Claude key is shared with Ask Artha and lives in the keychain only.
const aiClaudeKeyName = assistantKeyName;

AiMode parseAiMode(String? s) => AiMode.values.firstWhere((m) => m.name == s, orElse: () => AiMode.off);

/// One request that must come back as JSON matching [schema].
abstract interface class AiProvider {
  /// Shown to the user, e.g. "Claude" or "llama3.1 on this computer".
  String get label;

  /// Whether the user must approve the exact text before it is sent.
  bool get needsApproval;

  Future<Map<String, Object?>> json({
    required String system,
    required String user,
    required Map<String, Object?> schema,
  });
}

/// Ollama's chat API with a JSON-schema `format`. Plain http only for
/// addresses on the user's own machine or network.
class OllamaProvider implements AiProvider {
  OllamaProvider(String baseUrl, this.model, {http.Client? client})
    : base = checkOllamaUrl(baseUrl),
      _client = client ?? http.Client();
  final Uri base;
  final String model;
  final http.Client _client;

  @override
  String get label => '$model on ${base.host}';
  @override
  bool get needsApproval => false;

  @override
  Future<Map<String, Object?>> json({
    required String system,
    required String user,
    required Map<String, Object?> schema,
  }) async {
    final res = await _send(
      () => _client.post(
        base.resolve('/api/chat'),
        headers: {'content-type': 'application/json'},
        body: jsonEncode({
          'model': model,
          'stream': false,
          'format': schema,
          'options': {'temperature': 0},
          'messages': [
            {'role': 'system', 'content': system},
            {'role': 'user', 'content': user},
          ],
        }),
      ),
      who: 'The local model',
      timeout: const Duration(minutes: 5),
    );
    if (res.statusCode == 404) {
      throw AssistantException('The local model "$model" is not installed. Run: ollama pull $model');
    }
    final body = _decode(res, 'The local model');
    if (res.statusCode != 200) {
      throw AssistantException('The local model failed: ${body['error'] ?? res.statusCode}');
    }
    final content = switch (body) {
      {'message': {'content': final String c}} => c,
      _ => throw AssistantException('The local model sent an empty answer.'),
    };
    return _object(content, 'The local model');
  }
}

/// Rejects addresses that would send full ledger detail in the clear.
Uri checkOllamaUrl(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || uri.host.isEmpty || !(uri.scheme == 'http' || uri.scheme == 'https')) {
    throw AssistantException('Enter the local model address, like $defaultOllamaUrl');
  }
  if (uri.scheme == 'http' && !isLocalServerHost(uri.host)) {
    throw AssistantException('Use https:// for a model outside your own network');
  }
  return uri;
}

/// Claude with structured output. No web search: book checks need the
/// user's data, not the web.
class ClaudeProvider implements AiProvider {
  ClaudeProvider(this.apiKey, {http.Client? client, this.model = 'claude-opus-5-5'})
    : _client = client ?? http.Client();
  final String apiKey;
  final String model;
  final http.Client _client;
  static final endpoint = Uri.parse('https://api.anthropic.com/v1/messages');

  @override
  String get label => 'Claude';
  @override
  bool get needsApproval => true;

  @override
  Future<Map<String, Object?>> json({
    required String system,
    required String user,
    required Map<String, Object?> schema,
  }) async {
    final res = await _send(
      () => _client.post(
        endpoint,
        headers: {
          'x-api-key': apiKey,
          'anthropic-version': '2026-10-21',
          // A declined request is retried server-side on a fallback model.
          'anthropic-beta': 'server-side-fallback-2026-07-01',
          'content-type': 'application/json',
        },
        body: jsonEncode({
          'model': model,
          'max_tokens': 16000,
          'system': system,
          'messages': [
            {'role': 'user', 'content': user},
          ],
          'output_config': {
            'effort': 'medium',
            'format': {'type': 'json_schema', 'schema': schema},
          },
          'fallbacks': 'default',
        }),
      ),
      who: 'Claude',
      timeout: const Duration(seconds: 180),
    );
    final body = _decode(res, 'Claude');
    if (res.statusCode != 200) {
      throw AssistantException(switch (res.statusCode) {
        401 || 403 => 'The API key was not accepted. Check it in Settings.',
        429 => 'Too many requests for now. Wait a minute and try again.',
        >= 500 => 'Claude is busy. Try again shortly.',
        _ => 'Claude could not answer: ${_errorText(body) ?? res.statusCode}',
      });
    }
    switch (body['stop_reason']) {
      case 'refusal':
        throw AssistantException('Claude declined this check. Try the local model instead.');
      case 'max_tokens':
        throw AssistantException('The answer was too long. Check fewer accounts at a time.');
    }
    final text = StringBuffer();
    for (final block in (body['content'] as List?) ?? const []) {
      if (block case {'type': 'text', 'text': final String t}) text.write(t);
    }
    return _object(text.toString(), 'Claude');
  }

  static String? _errorText(Object? json) => switch (json) {
    {'error': {'message': final String m}} => m,
    _ => null,
  };
}

Future<http.Response> _send(
  Future<http.Response> Function() call, {
  required String who,
  required Duration timeout,
}) async {
  try {
    return await call().timeout(timeout);
  } on TimeoutException {
    throw AssistantException('$who took too long to answer. Try again.');
  } on http.ClientException {
    throw AssistantException(
      'Could not reach ${who == 'Claude' ? 'Claude' : 'the local model'}. Check it is running.',
    );
  }
}

Map<String, Object?> _decode(http.Response res, String who) {
  try {
    final json = jsonDecode(utf8.decode(res.bodyBytes));
    if (json is Map<String, Object?>) return json;
  } on FormatException {
    // Falls through.
  }
  throw AssistantException('$who sent an unreadable answer (${res.statusCode}).');
}

Map<String, Object?> _object(String text, String who) {
  try {
    final json = jsonDecode(text);
    if (json is Map<String, Object?>) return json;
  } on FormatException {
    // Falls through.
  }
  throw AssistantException('$who did not answer in the expected form. Try again.');
}
