/// Pulls statements from the user's own Paperless-ngx server.
///
/// Uses the documented REST API (version 10): token authentication, the tag
/// list, documents filtered by one tag newest first, and the original file
/// download. The token is sent only to the server the user entered:
///
/// * HTTPS is required, except for this machine and Tailscale addresses
///   (100.64.0.0/10, `*.ts.net`), whose traffic WireGuard already encrypts.
/// * Redirects are not followed, so the token never reaches another host.
/// * "Next page" links are followed only on the same origin.
/// * Downloads stop at [maxBytes].
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

class PaperlessException implements Exception {
  PaperlessException(this.message);
  final String message;
  @override
  String toString() => message;
}

class PaperlessTag {
  const PaperlessTag(this.id, this.name);
  final int id;
  final String name;
}

class PaperlessDocument {
  const PaperlessDocument(this.id, this.title, this.created, this.fileName);
  final int id;
  final String title;

  /// yyyy-MM-dd
  final String created;

  /// The name the file had when it was added, such as "statement.csv".
  final String fileName;
}

/// Checks a server address the user typed. Returns the cleaned base URL
/// (no trailing slash), or throws [PaperlessException] with the reason.
Uri paperlessBase(String input) {
  final u = Uri.tryParse(input.trim().replaceAll(RegExp(r'/+$'), ''));
  if (u == null || !u.hasScheme || u.host.isEmpty || (u.scheme != 'https' && u.scheme != 'http')) {
    throw PaperlessException('Enter the address as it opens in a browser, such as https://paperless.example');
  }
  if (u.userInfo.isNotEmpty || u.hasQuery || u.hasFragment) {
    throw PaperlessException('Enter only the server address, without a name, password or "?" part');
  }
  if (u.scheme == 'http' && !_privateTunnel(u.host)) {
    throw PaperlessException(
      'Use https:// so the token cannot be read on the way. Plain http:// is allowed only for '
      'this computer and Tailscale addresses.',
    );
  }
  return u;
}

bool _privateTunnel(String host) {
  final h = host.toLowerCase();
  if (h == 'localhost' || h == '127.0.0.1' || h == '::1' || h == '[::1]' || h.endsWith('.ts.net')) {
    return true;
  }
  final m = RegExp(r'^100\.(\d{1,3})\.\d{1,3}\.\d{1,3}$').firstMatch(h);
  if (m == null) return false;
  final second = int.parse(m[1]!);
  return second >= 64 && second <= 127;
}

class PaperlessClient {
  PaperlessClient(String server, this._token, {http.Client? client, this.maxBytes = 20 * 1024 * 1024})
    : base = paperlessBase(server),
      _http = client ?? http.Client();

  final Uri base;
  final String _token;
  final http.Client _http;
  final int maxBytes;

  static const _timeout = Duration(seconds: 30);

  void close() => _http.close();

  Future<http.StreamedResponse> _send(Uri url, {String accept = 'application/json; version=10'}) async {
    if (url.origin != base.origin) throw PaperlessException('The server pointed to another address; stopped');
    final req = http.Request('GET', url)
      ..followRedirects = false
      ..headers['Authorization'] = 'Token $_token'
      ..headers['Accept'] = accept;
    final http.StreamedResponse res;
    try {
      res = await _http.send(req).timeout(_timeout);
    } on PaperlessException {
      rethrow;
    } catch (e) {
      throw PaperlessException('Could not reach ${base.host}. Check the address and that the server is on.');
    }
    if (res.statusCode == 401 || res.statusCode == 403) {
      throw PaperlessException(
        'Paperless refused the token. Create a new one under My Profile and paste it here.',
      );
    }
    if (res.statusCode >= 300 && res.statusCode < 400) {
      throw PaperlessException(
        'The server tried to send Artha elsewhere. Use the address Paperless itself shows.',
      );
    }
    if (res.statusCode != 200) throw PaperlessException('Paperless answered with error ${res.statusCode}');
    return res;
  }

  Future<Uint8List> _bytes(http.StreamedResponse res) async {
    final out = BytesBuilder(copy: false);
    await for (final chunk in res.stream.timeout(_timeout)) {
      out.add(chunk);
      if (out.length > maxBytes) {
        throw PaperlessException('The file is over ${maxBytes ~/ 1048576} MB; not a statement');
      }
    }
    return out.takeBytes();
  }

  Future<Map<String, Object?>> _json(Uri url) async {
    final body = utf8.decode(await _bytes(await _send(url)), allowMalformed: true);
    final Object? j;
    try {
      j = jsonDecode(body);
    } on FormatException {
      throw PaperlessException('That address answered, but not as Paperless. Check the address.');
    }
    if (j is! Map<String, Object?>) throw PaperlessException('Unexpected answer from Paperless');
    return j;
  }

  /// Follows "next" links on the same server, up to [limit] results.
  Future<List<Map<String, Object?>>> _list(Uri first, int limit) async {
    final out = <Map<String, Object?>>[];
    Uri? url = first;
    while (url != null && out.length < limit) {
      final page = await _json(url);
      for (final r in (page['results'] as List?) ?? const []) {
        if (r is Map<String, Object?>) out.add(r);
      }
      final next = page['next'];
      url = next is String ? Uri.tryParse(next) : null;
      if (url != null && url.origin != base.origin) url = null;
    }
    return out.length > limit ? out.sublist(0, limit) : out;
  }

  Uri _api(String path, [Map<String, String>? query]) =>
      base.replace(path: '${base.path}/api/$path', queryParameters: query);

  Future<List<PaperlessTag>> tags() async {
    final rows = await _list(_api('tags/', {'page_size': '100', 'ordering': 'name'}), 1000);
    return [
      for (final r in rows)
        if (r['id'] is int && r['name'] is String) PaperlessTag(r['id'] as int, r['name'] as String),
    ];
  }

  /// Documents with [tagId], newest first.
  Future<List<PaperlessDocument>> documents(int tagId, {int limit = 50}) async {
    final rows = await _list(
      _api('documents/', {'tags__id__all': '$tagId', 'ordering': '-created', 'page_size': '$limit'}),
      limit,
    );
    return [
      for (final r in rows)
        if (r['id'] is int)
          PaperlessDocument(
            r['id'] as int,
            (r['title'] as String?) ?? 'Document ${r['id']}',
            ((r['created'] as String?) ?? '').split('T').first,
            _safeName((r['original_file_name'] as String?) ?? '${r['title'] ?? r['id']}'),
          ),
    ];
  }

  /// The file as it was added (not Paperless's archived PDF copy).
  Future<Uint8List> download(int id) async =>
      _bytes(await _send(_api('documents/$id/download/', {'original': 'true'}), accept: '*/*'));
}

/// A name for display and format detection only; never used as a path.
String _safeName(String s) {
  final base = s.split(RegExp(r'[\\/]')).last.replaceAll(RegExp(r'[\x00-\x1f]'), '').trim();
  return base.isEmpty ? 'document' : base;
}
