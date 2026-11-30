// Paperless-ngx client against a fake server: the documented API calls,
// and the rules that keep the token on the user's own server.
import 'dart:convert';

import 'package:artha/modules/finance/import/paperless.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  group('server address', () {
    test('https is accepted and cleaned', () {
      expect(paperlessBase('https://paperless.example/').toString(), 'https://paperless.example');
      expect(paperlessBase(' https://host.example/paperless ').path, '/paperless');
    });

    test('plain http only for this machine and Tailscale', () {
      for (final ok in [
        'http://localhost:8000',
        'http://127.0.0.1',
        'http://100.101.2.3',
        'http://box.tail1.ts.net',
      ]) {
        expect(() => paperlessBase(ok), returnsNormally, reason: ok);
      }
      for (final bad in [
        'http://paperless.example',
        'http://192.168.1.10',
        'http://100.200.1.1',
        'http://100.63.1.1',
      ]) {
        expect(() => paperlessBase(bad), throwsA(isA<PaperlessException>()), reason: bad);
      }
    });

    test('nonsense, credentials in the URL and other schemes are refused', () {
      for (final bad in [
        'paperless',
        'ftp://x.example',
        'https://user:pw@x.example',
        'https://x.example/?a=1',
        '',
      ]) {
        expect(() => paperlessBase(bad), throwsA(isA<PaperlessException>()), reason: bad);
      }
    });
  });

  group('API', () {
    late List<http.BaseRequest> seen;
    MockClient server(Future<http.Response> Function(http.Request r) handle) {
      seen = [];
      return MockClient((r) {
        seen.add(r);
        return handle(r);
      });
    }

    http.Response json(Object body) =>
        http.Response(jsonEncode(body), 200, headers: {'content-type': 'application/json'});

    test('tags, documents and download use the documented calls and headers', () async {
      final c = PaperlessClient(
        'https://pl.example',
        'secret-token',
        client: server((r) async {
          if (r.url.path == '/api/tags/') {
            return json({
              'count': 1,
              'next': null,
              'results': [
                {'id': 7, 'name': 'Bank statements'},
              ],
            });
          }
          if (r.url.path == '/api/documents/') {
            return json({
              'count': 1,
              'next': null,
              'results': [
                {
                  'id': 42,
                  'title': 'October',
                  'created': '2026-10-31T00:00:00Z',
                  'original_file_name': '../../evil/oct.csv',
                },
              ],
            });
          }
          if (r.url.path == '/api/documents/42/download/') return http.Response('Date,Amount\n', 200);
          return http.Response('not found', 404);
        }),
      );
      final tags = await c.tags();
      expect(tags.single.name, 'Bank statements');
      final docs = await c.documents(7);
      expect(docs.single.created, '2026-10-31');
      expect(docs.single.fileName, 'oct.csv', reason: 'path parts are dropped');
      final bytes = await c.download(42);
      expect(utf8.decode(bytes), 'Date,Amount\n');

      for (final r in seen) {
        expect(r.headers['Authorization'], 'Token secret-token');
        expect(r.followRedirects, isFalse);
      }
      expect(seen[0].headers['Accept'], 'application/json; version=10');
      expect(seen[1].url.queryParameters, {'tags__id__all': '7', 'ordering': '-created', 'page_size': '50'});
      expect(seen[2].url.queryParameters, {'original': 'true'});
    });

    test('next links are followed on the same server only', () async {
      final c = PaperlessClient(
        'https://pl.example',
        't',
        client: server((r) async {
          if (r.url.queryParameters['page'] == '2') {
            return json({
              'next': 'https://elsewhere.example/api/tags/?page=3',
              'results': [
                {'id': 2, 'name': 'b'},
              ],
            });
          }
          return json({
            'next': 'https://pl.example/api/tags/?page=2',
            'results': [
              {'id': 1, 'name': 'a'},
            ],
          });
        }),
      );
      expect((await c.tags()).map((t) => t.name), ['a', 'b']);
      expect(seen.every((r) => r.url.host == 'pl.example'), isTrue);
    });

    test('a redirect, a refused token and an oversized file stop with a clear message', () async {
      final redirect = PaperlessClient(
        'https://pl.example',
        't',
        client: server((r) async => http.Response('', 302, headers: {'location': 'https://evil.example/'})),
      );
      expect(redirect.tags(), throwsA(isA<PaperlessException>()));

      final refused = PaperlessClient(
        'https://pl.example',
        't',
        client: server((r) async => http.Response('', 401)),
      );
      expect(
        refused.tags(),
        throwsA(isA<PaperlessException>().having((e) => e.message, 'message', contains('token'))),
      );

      final html = PaperlessClient(
        'https://pl.example',
        't',
        client: server((r) async => http.Response('<html>Sign in</html>', 200)),
      );
      expect(
        html.tags(),
        throwsA(isA<PaperlessException>().having((e) => e.message, 'm', contains('not as Paperless'))),
      );

      final big = PaperlessClient(
        'https://pl.example',
        't',
        maxBytes: 10,
        client: server((r) async => http.Response('x' * 100, 200)),
      );
      expect(
        big.download(1),
        throwsA(isA<PaperlessException>().having((e) => e.message, 'm', contains('MB'))),
      );
    });
  });
}
