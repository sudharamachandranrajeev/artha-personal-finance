// "Share to Artha": the platform hands files over in memory; names are
// labels only, and any file that could not be taken stops the import.
import 'dart:typed_data';

import 'package:artha/modules/finance/import/statement.dart';
import 'package:artha/modules/finance/ui/share_intake.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('shared files arrive as name and bytes', () {
    final files = sharedFiles([
      {
        'name': 'october.pdf',
        'bytes': Uint8List.fromList([1, 2]),
      },
      {
        'name': null,
        'bytes': Uint8List.fromList([3]),
      },
    ]);
    expect([for (final f in files) f.name], ['october.pdf', 'Shared file']);
    expect(files.first.bytes, [1, 2]);
  });

  test('a file too big or unreadable stops the import with a reason', () {
    expect(
      () => sharedFiles([
        {'name': 'huge.pdf', 'error': 'too big'},
      ]),
      throwsA(isA<StatementFormatException>().having((e) => e.message, 'message', contains('over 20 MB'))),
    );
    expect(
      () => sharedFiles([
        {'name': 'x.pdf', 'error': 'unreadable'},
      ]),
      throwsA(
        isA<StatementFormatException>().having((e) => e.message, 'message', contains('could not be read')),
      ),
    );
  });
}
