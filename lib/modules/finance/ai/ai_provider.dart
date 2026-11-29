/// Optional AI help for the books. The user picks one provider per device in
/// Settings, so one can stand in when the other breaks:
///
/// * local: an Ollama model on this computer or the user's own network. It
///   sees full detail and nothing leaves the user's machines.
/// * an API key (Claude, OpenAI, Google Gemini, OpenRouter or any
///   OpenAI-compatible service): full detail, but only after the user has
///   read and approved what is sent.
/// * a subscription through its official command-line tool (Claude Code,
///   Codex, Antigravity) on desktop; see cli_provider.dart. Also approved
///   first.
///
/// AI never writes to the ledger. It returns suggestions; the user applies
/// them through the normal, validated ledger methods.
library;

import 'dart:async';
import 'dart:convert';

import 'package:brahma_core/brahma_core.dart';
import 'package:http/http.dart' as http;

import '../insights/assistant.dart' show AssistantException, assistantKeyName;

/// What the user picked. Names are stored, so never rename one.
enum AiMode { off, local, claude, openai, gemini, openrouter, custom, claudeCode, codex, antigravity }

/// Device settings (local, not synced: addresses and tools are per machine).
const aiModeSetting = 'ai.mode';

/// The model chosen for [m], when it has one.
String aiModelSetting(AiMode m) => 'ai.${m.name}.model';
const aiCustomUrlSetting = 'ai.custom.url';

/// Keychain name for [m]'s API key. Claude's is shared with Ask Artha.
String aiKeyName(AiMode m) => m == AiMode.claude ? assistantKeyName : 'artha.ai.${m.name}.key';
const aiOllamaUrlSetting = 'ai.ollama.url';
const aiOllamaModelSetting = 'ai.ollama.model';
const defaultOllamaUrl = 'http://localhost:11434';

/// The Claude key is shared with Ask Artha and lives in the keychain only.
const aiClaudeKeyName = assistantKeyName;

AiMode parseAiMode(String? s) => s == 'geminiCli'
    // Google moved subscriptions from Gemini CLI to Antigravity.
    ? AiMode.antigravity
    : AiMode.values.firstWhere((m) => m.name == s, orElse: () => AiMode.off);

/// One request that must come back as JSON matching [schema].
abstract interface class AiProvider {
  /// Shown to the user, e.g. "Claude" or "llama3.1 on this computer".
  String get label;

  /// Whether the user must approve the exact text before it is sent.
  bool get needsApproval;

  /// Where the text goes and who pays, shown when asking for approval.
  String get sendNote;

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
  String get sendNote => 'It stays on your own computers.';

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
Uri checkOllamaUrl(String raw) => checkAiUrl(raw, example: defaultOllamaUrl);

/// An http(s) address; plain http only on the user's own machine or network.
Uri checkAiUrl(String raw, {required String example}) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || uri.host.isEmpty || !(uri.scheme == 'http' || uri.scheme == 'https')) {
    throw AssistantException('Enter the address, like $example');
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
  String get sendNote => 'It is sent once, over HTTPS, and billed to your Anthropic account.';

  /// Model ids this key can use, newest first.
  Future<List<String>> models() async {
    final res = await _send(
      () => _client.get(
        Uri.parse('https://api.anthropic.com/v1/models?limit=100'),
        headers: {'x-api-key': apiKey, 'anthropic-version': '2026-10-21'},
      ),
      who: 'Claude',
      timeout: const Duration(seconds: 30),
    );
    return modelIds(res, 'Claude');
  }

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
        throw AssistantException('Claude declined this check. Try another provider.');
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
      who == 'The local model'
          ? 'Could not reach the local model. Check it is running.'
          : 'Could not reach $who. Check your internet connection.',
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

/// `{"data": [{"id": ...}]}`, the list shape Anthropic and OpenAI-style
/// services share.
List<String> modelIds(http.Response res, String who) {
  final body = _decode(res, who);
  if (res.statusCode == 401 || res.statusCode == 403) {
    throw AssistantException('The API key was not accepted. Check it in Settings.');
  }
  if (res.statusCode != 200) throw AssistantException('$who did not list its models (${res.statusCode}).');
  return [
    for (final m in (body['data'] as List?) ?? const [])
      if (m case {'id': final String id}) id,
  ];
}

/// The services that speak OpenAI's chat format, with where to get a key.
enum OpenAiService {
  openai('OpenAI', 'https://api.openai.com/v1', 'platform.openai.com, under API keys'),
  gemini(
    'Google Gemini',
    'https://generativelanguage.googleapis.com/v1beta/openai',
    'aistudio.google.com, under Get API key',
  ),
  openrouter('OpenRouter', 'https://openrouter.ai/api/v1', 'openrouter.ai, under Keys'),
  custom('Custom service', '', "the service's own website");

  const OpenAiService(this.title, this.baseUrl, this.keyFrom);
  final String title;
  final String baseUrl;
  final String keyFrom;
}

/// OpenAI's chat completions API, which OpenAI, Google Gemini, OpenRouter
/// and most other services (DeepSeek, Groq, Mistral, LM Studio...) accept.
///
/// Structured output is asked for with a strict JSON schema. A service that
/// refuses that (HTTP 400) is asked again in plain JSON mode, then with no
/// format at all, with the schema written into the instructions. The
/// answer is checked the same way either way.
class OpenAiCompatibleProvider implements AiProvider {
  OpenAiCompatibleProvider({
    required this.title,
    required String baseUrl,
    required this.model,
    this.apiKey,
    http.Client? client,
  }) : base = checkAiUrl(baseUrl, example: 'https://api.example.com/v1'),
       _client = client ?? http.Client();
  final String title;
  final Uri base;
  final String model;

  /// Null or empty for a local service that needs none.
  final String? apiKey;
  final http.Client _client;

  bool get _local => isLocalServerHost(base.host);

  @override
  String get label => '$title ($model)';
  @override
  bool get needsApproval => !_local;
  @override
  String get sendNote => _local
      ? 'It stays on your own computers.'
      : 'It is sent once, over HTTPS, and billed to your $title account.';

  Uri _at(String path) => Uri.parse('${base.toString().replaceAll(RegExp(r'/+$'), '')}/$path');

  Map<String, String> get _headers => {
    'content-type': 'application/json',
    if (apiKey case final k? when k.isNotEmpty) 'authorization': 'Bearer $k',
  };

  Future<List<String>> models() async {
    final res = await _send(
      () => _client.get(_at('models'), headers: _headers),
      who: title,
      timeout: const Duration(seconds: 30),
    );
    return modelIds(res, title)..sort();
  }

  @override
  Future<Map<String, Object?>> json({
    required String system,
    required String user,
    required Map<String, Object?> schema,
  }) async {
    final withSchema = '$system\n\n$schemaInstruction${jsonEncode(schema)}';
    final attempts = <(Map<String, Object?>?, String)>[
      (
        {
          'type': 'json_schema',
          'json_schema': {'name': 'answer', 'strict': true, 'schema': schema},
        },
        system,
      ),
      ({'type': 'json_object'}, withSchema),
      (null, withSchema),
    ];
    late http.Response res;
    late Map<String, Object?> body;
    for (final (format, instructions) in attempts) {
      res = await _send(
        () => _client.post(
          _at('chat/completions'),
          headers: _headers,
          body: jsonEncode({
            'model': model,
            'messages': [
              {'role': 'system', 'content': instructions},
              {'role': 'user', 'content': user},
            ],
            'response_format': ?format,
          }),
        ),
        who: title,
        timeout: const Duration(minutes: 5),
      );
      body = _decode(res, title);
      // 400 usually means this service does not take that response format.
      if (res.statusCode != 400) break;
    }
    if (res.statusCode != 200) {
      throw AssistantException(switch (res.statusCode) {
        401 || 403 => 'The $title API key was not accepted. Check it in Settings.',
        404 => '$title has no model "$model". Choose another in Settings.',
        429 => '$title says too many requests, or the account is out of credit. Try again later.',
        >= 500 => '$title is busy. Try again shortly.',
        _ => '$title could not answer: ${_openAiError(body) ?? res.statusCode}',
      });
    }
    final choice = switch (body['choices']) {
      [final Map<String, Object?> c, ...] => c,
      _ => throw AssistantException('$title sent an empty answer.'),
    };
    if (choice['finish_reason'] == 'length') {
      throw AssistantException('The answer was too long. Check fewer accounts at a time.');
    }
    return switch (choice['message']) {
      {'refusal': final String r} when r.isNotEmpty => throw AssistantException(
        '$title declined this check. Try another provider.',
      ),
      {'content': final String c} => looseJsonObject(c, title),
      _ => throw AssistantException('$title sent an empty answer.'),
    };
  }

  static String? _openAiError(Object? json) => switch (json) {
    {'error': {'message': final String m}} => m,
    _ => null,
  };
}

/// Put before the schema when a provider cannot enforce it.
const schemaInstruction =
    'Answer with one JSON object only, no other text, matching this JSON Schema exactly:\n';

/// The JSON object in [text], allowing for ```json fences or a sentence
/// around it.
Map<String, Object?> looseJsonObject(String text, String who) {
  final start = text.indexOf('{'), end = text.lastIndexOf('}');
  if (start >= 0 && end > start) {
    try {
      final json = jsonDecode(text.substring(start, end + 1));
      if (json is Map<String, Object?>) return json;
    } on FormatException {
      // Falls through.
    }
  }
  throw AssistantException('$who did not answer in the expected form. Try again.');
}
